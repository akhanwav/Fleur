# Rivulet - Claude Context

Rivulet is a tvOS media client for Plex and IPTV. The primary surfaces (Home, Library, Search, Discover, Media Detail, the preview carousel, Person detail, Music, and the player chrome) are **UIKit**, as is Settings; SwiftUI remains for thin navigation shells and Live TV slots.

**UIKit is the default. Do not add SwiftUI to a primary surface.** When you find SwiftUI in one, assume it is a leftover and check reachability before building on it.

**The rule covers enhancements, not just new surfaces.** A substantial addition to
an existing SwiftUI file on a UIKit surface is a signal to port that file, not to
extend it. The player's render layers count as a UIKit surface even though the
overlays themselves are still SwiftUI: they are non-interactive, so they never
fought the focus engine, which is the only reason they survived this long.
The subtitle overlays are the worked example, and staying in SwiftUI cost three
hacks UIKit does not need:
- SwiftUI `Text` has no stroke, so the caption outline draws the whole string 8
  times at offsets. `NSAttributedString` with a negative `.strokeWidth` is one pass.
- A text box cannot be measured without a layout pass, so cue placement estimates
  half the box height and is wrong for multi-line cues. `boundingRect` is exact.
- `LiveTVAetherPlayerViewController` wraps the overlay in a `UIHostingController`
  and rebuilds its root view from five call sites, because nothing observes the
  player from SwiftUI. A plain subview needs none of that.

**A clean SwiftLint run does not mean you complied.** The
`swiftui_import_on_uikit_surface` rule only scans paths matching
`Views/**/UIKit/**`. Everything under `Views/Player/`, `Views/Player/Aether/`, and
`Services/**` is invisible to it. Judge by the surface the code renders on, not by
whether the linter fired.

**Detail is UIKit, with no SwiftUI fallback.** Every route lands on the same two surfaces: `MediaItemDetailPageViewController` for episodes, `PreviewCarouselViewController(standaloneDetail:)` for everything else. That holds for in-app taps, tile-menu "More Info" / "Go to …", hero Info, and `rivulet://detail` deep links from Top Shelf / Siri (`TVSidebarView.presentDetailForDeepLink`). The old SwiftUI `MediaDetailView` + `MediaItemContextMenu` + `SummarySheet` are **deleted** (`c0b0bf7`); if you find a comment referencing them, it is stale.

The video player is **AetherPlayer** — an adapter around AetherEngine (FFmpeg demux + HLS-fMP4 remux + AVPlayer, with HDR10+ / HLG / EAC3+JOC Atmos, plus a software sample-buffer backend for AV1 / VP9 / MPEG-2 / VC-1 / MPEG-4p2). It is the only player: VOD **and** Live TV. Video MUST render through the engine surface (`AetherVideoSurfaceView` → `engine.bind(view:)`), never an AVPlayerLayer on `currentAVPlayer`. The only other path is `hls`: AVPlayer on a Plex server transcode, used when no direct-play URL exists or as the fallback after an Aether startup failure. `ContentRouter.plan(...)` picks aether vs hls per item. (RPlayer and the localRemux/avPlayerDirect routes have been removed — see git history.)

## Quick Reference

- **Platform**: tvOS 26+ (Apple TV)
- **Language**: Swift 6
- **UI Framework**: UIKit for the primary surfaces (see above); SwiftUI for the rest
- **Video Player**: AetherPlayer for VOD and Live TV; AVPlayer only for the `hls` route (server transcode, primary-when-no-direct-URL or Aether fallback). See `Docs/RIVULET_PLAYER.md`.
- **AetherEngine**: consumed as an **upstream** SwiftPM dependency (`superuser404notfound/AetherEngine`), pinned `exactVersion` (7.49.0). **There is no fork** — engine fixes need an upstream release or a host-side workaround; do not propose editing engine sources. Bumping it has a procedure: use the `aether-update` skill. Every bump gets a changelog line. FFmpeg + libdovi arrive **only transitively through Aether**; there is no app-level FFmpeg layer and no direct FFmpegBuild dependency. Since FFmpegBuild 2.0.0 the FFmpeg libs ship as **embedded dynamic frameworks** in `Rivulet.app/Frameworks/` — their `MinimumOSVersion` (26.0) must stay >= `TVOS_DEPLOYMENT_TARGET` (26.0), so do not raise the deployment target.
- **Design Guide**: See `Docs/DESIGN_GUIDE.md` for UI/UX patterns
- **Repo is public**: keep commit messages short and plain; no internal detail.
- **User-facing name**: "PLOX" on Apple TV. It lives once, as `CFBundleDisplayName` in
  `Rivulet/Info.plist`, and code reads it through `AppName.display`; never write the
  name into a user-facing string. Types, modules, bundle IDs, logging subsystems and
  the IPTV user agent (`LiveTVClientIdentity`) stay "Rivulet", and Licenses & Legal
  keeps Rivulet's credit and licence.

## Project Structure

Four code roots. `RivuletCore/` is a buildable folder compiled into BOTH app
targets (not a module — `internal` spans each target); `Rivulet/` is the tvOS
app, `RivuletiOS/` the iOS app. See "Platform Boundary" below for what goes
where.

```
RivuletCore/            # Shared tvOS + iOS. The ONE Plex client (PlexNetworkManager,
│                       #   PlexAuthManager, PlexUserProfileManager), Models/Plex,
│                       #   TMDB, IntroDBClient, WatchProgressPolicy, IPTV parsers,
│                       #   Security (attest, keychain), Sentry startup, Secrets,
│                       #   OpenSourceLicenses, Plex watchlist, LiveTV/ (the ONE
│                       #   Live TV stack: LiveTVDataStore, Plex + IPTV providers,
│                       #   LiveTVSourceConnector, LiveShelves), IPTV/ (parsers,
│                       #   DispatcharrService). NO #if os(...), lint-enforced.
RivuletiOS/             # iOS/iPadOS app (SwiftUI). Shell/ (tabs, Account sheet,
│                       #   navigation contract), Plex/ (IOSPlexSession + its
│                       #   extensions, IOSPlexAdapters, Home/Library/Detail views;
│                       #   no endpoint code), Search/, Settings/, LiveTV/ (views
│                       #   over the shared LiveTVDataStore), Player/ (iOS
│                       #   AetherPlayer, IOSPlaybackController: PiP, Now Playing),
│                       #   Downloads/ (background transfer, download center, list;
│                       #   records + offline progress live in RivuletCore/Downloads).
Rivulet/                # The tvOS app — everything below.
├── Models/
│   ├── Plex/           # (moved to RivuletCore/Models/Plex)
│   ├── Shared/         # RivuletLink (the one rivulet:// definition) and TopShelfItem,
│   │                   #   both also compiled into the Top Shelf extension
│   └── SwiftData/      # Persistent models (Channel, EPGProgram, PlexServer)
├── Services/
│   ├── DeepLinkHandler.swift  # Opens a RivuletLink or Siri activity once the shell is ready
│   ├── Plex/
│   │   ├── (PlexDataStore, …; the Plex client lives in RivuletCore/Plex)
│   │   └── Playback/   # AetherPlayer + routing/remux (see Docs/RIVULET_PLAYER.md),
│   │       │           #   HLSTrustRelay (loopback relay for the hls route)
│   │       ├── Pipeline/     # ContentRouter (routing decisions)
│   │       ├── ContentFilter/ # Local mute/skip filter (see "Content Filter (VOD)"),
│   │       │                  #   SubtitleImageReader (reads image subtitles on device)
│   │       └── Subtitles/    # CaptionAppearance (system caption settings), SubtitleCue,
│   │                          #   VTT/SRT/ASS parsers (content-filter only; captions are not app-parsed)
│   ├── LiveTV/         # LiveTVSessionHandoff (store + providers live in RivuletCore/LiveTV)
│   ├── Insights/       # InsightsTriviaClient, InsightsShowIDResolver (in-player cast/trivia panel)
│   ├── Cache/          # CacheManager, ImageCacheManager, TopShelfComposer,
│   │                   #   TopShelfImageCompositor (Top Shelf artwork and logo placement)
│   └── Focus/          # FocusMemory (tvOS section focus restoration)
├── Views/
│   ├── Player/         # UniversalPlayerView, UniversalPlayerViewModel, PlayerContainerViewController,
│   │                   #   AVPlayerLayerView, TrackSelectionSheet, PlayerPresenter
│   │   ├── Aether/     # AetherVideoSurfaceView, AetherSubtitleCue
│   │   ├── Subtitles/  # SubtitleModel (cue store; publishes the active set)
│   │   ├── UIKit/      # CaptionOverlayView (the only caption renderer),
│   │   │               #   PlayerRailView, PlayerRailPanelView, PlayerProgressBarView,
│   │   │               #   PlayerInfoPaneViews (AVKit info pane: Info card, card rows), UpNextRowState,
│   │   │               #   pills (canonical player chrome, cloned from AVKit; DEBUG AVKitScrubProbe measures it),
│   │   │               #   Insights* views (in-player cast/trivia pane; backed by Services/Insights + TMDB)
│   │   └── PostVideo/  # Post-playback summary overlays
│   ├── Media/          # PreviewContext, HeroBackdropSupport, FocusScrollMotion
│   │   ├── UIKit/, PlexHome/UIKit/, MediaDetail/UIKit/, Person/UIKit/, Library/UIKit/, PreviewCarousel/UIKit/
│   │   │              #   The canonical UIKit home/detail/library/person/carousel surfaces.
│   │   │              #   UIKit/Cells/ContinueWatchingCard{Compositor,Placement,Cache} build the
│   │   │              #   Continue Watching card and hold the shared artwork analysis;
│   │   │              #   PlexHome/UIKit/HeroScrim reads it for the Home hero
│   │   └── Hero/       # HeroPlaySession + hero support (SwiftUI HeroBackdropLayer/OverlayContent removed)
│   ├── Music/UIKit/    # MusicLibraryViewController (+ MusicLibrarySidebarView, MusicBrowseViewController),
│   │                   #   MusicAlbumViewController (album and playlist), MusicArtistViewController,
│   │                   #   MusicNowPlayingViewController (+ MusicQueueStripView, MusicLyricsPaneView),
│   │                   #   MusicChrome (the shared primitives), MusicLockupCell, MusicTrackRowCell,
│   │                   #   MusicMenus, MusicPresenter. A measured clone of Apple Music on tvOS 26.
│   ├── Discover/       # DiscoverViewModel (SwiftUI Discover* views removed; UIKit home renders Discover)
│   ├── LiveTV/         # EPGGuideView + GuideLayoutView (56-style guide), LiveChannelsPaneView,
│   │                   #   LiveTVAetherPlayerViewController (UIKit live rail), LiveTVContainerView,
│   │                   #   MultiStreamViewModel; UIKit/: LiveBrowseViewController ("What's On"),
│   │                   #   LiveMultiviewViewController, LiveCardCell, LiveMiniPlayerView
│   ├── Settings/       # SettingsDescriptors, SettingsModels, PlexAuthView
│   │   └── UIKit/      # SettingsContainer/Page VCs, SettingsCell, SettingsPageModels (canonical)
│   ├── Components/     # CachedAsyncImage, GlassRowStyle, WhatsNewView,
│   │                   #   ProfilePickerOverlay (launch gate), ProfileSwitcherPopup (sidebar panel)
│   └── TVNavigation/   # TVSidebarView (tab content, launch gates), RootShellHost,
│       │               #   MenuPressInterceptor, NavigationEnvironment
│       └── UIKit/      # RootShellViewController, ShellSidebarViewController,
│                       #   ShellSidebarModel (the custom sidebar, see "Sidebar and profiles")
└── Docs/                   # gitignored, maintainer-local (see Build & Run note)
    ├── RIVULET_PLAYER.md   # Canonical player reference (routing, AetherPlayer + AVPlayer)
    └── DESIGN_GUIDE.md     # UI/UX documentation
```

## Platform Boundary (tvOS / iOS)

Three buildable folders, three memberships. `Rivulet/` is the tvOS app.
`RivuletiOS/` is the iOS/iPadOS app. `RivuletCore/` is compiled into both. All
three are `PBXFileSystemSynchronizedRootGroup`s, so a file joins its targets by
where it sits on disk and never needs a project edit. Do not add shared code by
hand-listing `PBXBuildFile` entries in the iOS target: that list has to be
maintained inside `project.pbxproj`, which is the worst merge surface in the repo.

**Shared code contains no `#if os(...)`.** That single rule is the boundary, and
it is the only thing keeping the iOS app from taxing tvOS work. It is
lint-enforced: `platform_conditional_in_shared_code` in `.swiftlint.yml` errors
on any platform directive under `RivuletCore/`. When a shared
file needs a platform branch, the file is in the wrong place: lift the
platform-specific part out into `Rivulet/` or `RivuletiOS/`. Do not add the
ifdef. PR 284 arrived with both failure modes and they are the worked examples:
an `#if os(tvOS)` around `M3UParser.toUnifiedChannel` (the fix is to move that
extension next to `UnifiedChannel`, after which the parser needs no conditional
at all), and an `#if os(iOS)/#else` wrapping two unrelated `AetherPlayer`
classes in one 1799-line file (the fix is two files).

### What qualifies as shared

The test is **"must a bug found on one platform be fixed on both?"**, not "does
it compile everywhere."

Yes, so it belongs in `RivuletCore/`: anything encoding how Plex or IPTV
actually behaves. `PlexNetworkManager` (`includeGuids=1`, the three Discover
hosts, account-vs-server token, `includeHttps=1&includeRelay=1`, the transcode
profile params), `Models/Plex/`, `PlexLiveTVProvider` + `PlexLiveTVModels` + the
timeline keepalive, `WatchProgressPolicy`, `ContentRouter`, `TrackIntent`,
`MediaTrack`, `StreamBodyClassifier`, the IPTV parsers, `Services/Security/`,
`Services/MediaProvider/`, `CacheManager`, `LibraryGUIDIndex`, `PlexAuthManager`,
`LiveTVDataStore`.

No, so it stays in `Rivulet/`: all of `Views/` (focus engine, morphs, Siri
Remote), `Services/Input/`, `Services/Focus/`, the Top Shelf composer and
extension, `Services/Siri/`, `DisplayCriteriaManager` (`AVDisplayManager` is
tvOS-only), and `PlexDataStore` — it carries tvOS-home-shaped state (the
`mergedItems` cache, the Continue Watching merge), so iOS goes through
`Services/MediaProvider/` instead.

**An import of UIKit or SwiftUI does not make a file tvOS-only.** Both exist on
iOS, and `ObservableObject` / `@Published` are the only reason most of the
service layer imports them. Of ~33k lines across `Services/` and `Models/`,
exactly four files touch genuinely tvOS-only API: the three in `Services/Input/`
plus `DisplayCriteriaManager`. Judge by tvOS-only frameworks (`TVServices`,
`TVUIKit`, `AVDisplayManager`) and focus/press API, nothing else.

Move files into `RivuletCore/` when a slice actually needs them, not
speculatively. The list above is the destination, not a migration order.

The Plex stack is already across: `PlexNetworkManager`, `PlexAuthManager`,
`PlexUserProfileManager`, `Models/Plex/`, the TMDB client, `IntroDBClient`,
`WatchProgressPolicy`, the attested `URLSession`, and the Sentry startup.
So is the Live TV stack: `LiveTVDataStore`, `PlexLiveTVProvider` + the timeline
keepalive, `IPTVProvider`, `DispatcharrService`, `LiveTVSourceConnector` (the
verify-then-add behind both apps' add-source forms) and `LiveShelves` (What's On
rows). **There is exactly one Plex client.** `RivuletiOS/Plex/` holds
`IOSPlexSession` (the iOS content store, counterpart of `PlexDataStore`, with its
`+Account`/`+Content`/`+Playback` extensions), `IOSPlexAdapters` (display
accessors) and the SwiftUI views; no endpoint code. Never add a second decoder for a Plex
endpoint to the iOS folder; a bug fixed in the shared client must be the fix
for both apps.

### Host injection instead of platform conditionals

Where shared code genuinely differs per platform, the app injects the
difference at launch — the shared file stays free of `#if os(...)` and of
references to per-platform types:

- `PlexAPI.platform` / `PlexAPI.deviceName` are `static var`s defaulting to
  the tvOS values; `RivuletiOSApp.init` overrides them before any request is
  built. Not `UIDevice.systemName`, which splits iPads across "iOS"/"iPadOS".
- `PlexAuthManager.onAuthenticated` / `.onSignedOut` and
  `PlexUserProfileManager.onProfileChanged` / `.onInitialProfileSelected` are
  closures the host sets at launch (tvOS → `PlexDataStore`, iOS →
  `IOSPlexSession`). The managers own identity; content stores are per
  platform. `onAuthenticated` is awaited on purpose — it prefetches the
  libraries the tvOS sidebar needs on its first build.
- `SentryStartup.start(platform:)` takes the platform from the caller for the
  same reason.

RivuletCore is compiled into each app target, not built as a module, so
`internal` visibility spans the whole target and no `public` is needed. That
also means an extension on a shared type inside `RivuletiOS/` is not a
retroactive conformance.

### The player split

`AetherPlayer` is three pieces in two homes. The engine mapping (state and track
translation, cue conversion, background→foreground reload, mute persistence
across Aether's internal player swaps) is platform-neutral and belongs in
`RivuletCore`. The `PlayerProtocol` conformance stays tvOS. iOS has its own
adapter, `RivuletiOS/Player/AetherPlayer.swift` (the only iOS file that imports
AetherEngine), driven by `IOSPlaybackController` (PiP, background audio, Now
Playing). The mapping has not moved to `RivuletCore` yet, so a mapping fix
currently lands in both adapters. This is not bookkeeping: keeping both classes in one
file also forced `@preconcurrency import AVFoundation` above the conditional,
which silently loosened Swift 6 Sendable checking on the *shipping tvOS player*
for the iOS half's benefit.

### Folders, not a SwiftPM package

A local `RivuletCore` package would enforce the boundary at compile time, but
every shared symbol would need `public` — a mechanical diff across 170+ files
touching every access modifier. The folder buys the same boundary for a day's
work, and the lint rule above makes the no-`#if` half mechanical. What lint
cannot catch is a shared file quietly referencing a per-platform type; if that
starts happening, the package is the escalation — it is the enforcement
mechanism for a rule that discipline is failing to hold, not an upgrade to
reach for on its own.

## Key Architectural Patterns

### Focus Management (tvOS)

**On the primary (UIKit) surfaces, focus is the UIKit focus engine**: `preferredFocusEnvironments`, `didUpdateFocus`, `setNeedsFocusUpdate`, and `pressesBegan` for Siri Remote input. Use the `rivulet-tvos-uikit` skill before writing or debugging any of it — the focus/press/morph traps there are already solved and are not guessable.

The SwiftUI primitives below apply only to the remaining SwiftUI surfaces (Live TV slots, nav shells). No custom focus scope manager; isolation comes from system mechanisms:

- **`fullScreenCover`** — automatic focus isolation for overlays/popups
- **The sidebar is the UIKit shell** (`RootShellViewController` + `ShellSidebarViewController`), not `TabView(.sidebarAdaptable)`: the shell drives sidebar/content focus (`expandSidebar` / `collapseSidebar`, the edge catcher), and `TVSidebarView` only builds tab content
- **`@FocusState` + `.onAppear`** — setting initial focus in presented views
- **`FocusMemory`** — remembers and restores focus within scrollable sections

```swift
// Section focus memory
.focusSection()
.remembersFocus(key: "uniqueSectionKey", focusedId: $focusedItemId)

// Initial focus in fullScreenCover (no Namespace/resetFocus needed)
.onAppear {
    focusedUserId = profileManager.selectedUser?.id
}
```

### Sidebar and profiles

**The sidebar is custom, and its reference is the Apple TV app's sidebar.** The
Apple TV app does not use UIKit's system tab sidebar: it builds its own on a
split view, with its own panel radius, row pitch, focus platter and icon column.
`ShellSidebarViewController`'s `Metrics` are measured against that. Do not
measure the system sidebar (`UITabBarController`, `TabView(.sidebarAdaptable)`)
as the reference: its numbers differ (a 52 pt panel radius against the Apple TV
app's 40), and matching it moves Rivulet away from the app it sits beside. Only
the panel frame, the pill origin and the morph timing still come from the system
sidebar.

- **`RootShellViewController` is the shell**: one content child per tab, the
  sidebar as chrome, the left-edge focus catcher and the Menu policy. SwiftUI
  stays the tab authority. The shell reports intent through `onTabChange`, and
  `TVSidebarView`'s selection binding pushes the result back. The rows come from
  `ShellSidebarModel.sections`, which is pure and unit-tested.
- **The profile row is not a tab.** Selecting `.account` never becomes
  `selectedTab`: with more than one profile it presents `ProfileSwitcherPopup`
  (the profile panel), and while that is up the collapsed pill names the user.
  Closing the panel on the profile it opened on reopens the sidebar on the
  profile row (`profileRowRequest`). Switching to another profile goes to Home
  with the sidebar closed (`collapseRequest`), as the Apple TV app does.
- **"Profile Picker on Launch" is a hard gate.** `ProfilePickerOverlay` reports a
  chosen profile through `onSelected`; `TVSidebarView` re-presents the picker on
  any other close, so Menu cannot dismiss it into the last profile's content.
  Content, What's New and a held deep link (`DeepLinkHandler.isShellReady`) all
  wait behind it. The same gate comes up mid-session when
  `needsProfileSelection` turns true, and it stops music and dismisses whatever
  is presented first, because the picker cannot present over a player.

### Remote Input (every remote type)

**tvOS delivers remote input on two disjoint transports, and a surface must
handle both.** A touch-surface swipe (Siri Remote, iPhone Remote) arrives as
`.indirect` `UITouch`es feeding the focus engine and NEVER as an arrow
`UIPress`; d-pad and clickpad-edge clicks, IR and HDMI-CEC remotes, and
keyboards send ONLY discrete arrow `UIPress`es. The iPhone Remote emits NO
arrow presses at all, so any press-only interaction is a hard wall for it,
not a degraded one. Focusable surfaces get both transports for free — the
engine translates everything. A surface is broken exactly when it is
focusless AND single-transport, or when a needed hand-off is press-only.

- **New focusless directional surface → use `DirectionalInputBinding`**
  (`Services/Input/`). One call installs arrow-press taps, optional holds at
  `InputConfig.holdThreshold`, and `.indirect` swipe recognizers, funneled
  into one callback, so one transport cannot be adopted without the other.
  Adopters: `LiveTVPressCatcher`, `InfoPopupViewController`, Music's Now
  Playing anchor.
- **A sometimes-focusable surface claiming swipes must gate in
  `gestureRecognizerShouldBegin`, never by bailing inside the handler.** A
  recognizer that begins has already cancelled the focus engine's move, so a
  handler-side bail still eats the swipe. The carousel's horizontal paging
  swipes shipped exactly this bug (claimed unconditionally, which made
  swiping between the detail action buttons dead on every touch remote); the
  gate is `state.isCarouselInputEnabled` in `PreviewCarouselViewController`.
- **Focusable surface whose press half is a declined-press `pressesBegan`
  override → `DirectionalInputBinding(gatedSwipesOn:)`.** The press override
  is correct there (engine acts first, declined presses bubble); the gated
  swipes are its touch-remote twin. The gate must claim exactly the moves
  the engine cannot perform — reuse the press override's own predicates
  (`canEscapeUpward`, `containsFocus`, would-a-step-move). Adopters: the
  Live TV guide (`EPGGuideView`) and the player's content anchor. The
  player's info panes don't need it: a `UIFocusGuide` between the pills and
  the pane carries Up and Down.
- **A focusless surface that hands some touches to another recognizer passes
  `swipeGate`.** The focusless binding claims its swipes unconditionally
  unless `swipeGate` is given; then each swipe asks it in
  `gestureRecognizerShouldBegin`. Music's Now Playing anchor is the adopter:
  over loaded lyrics with the controls hidden, vertical touches belong to one
  indirect pan that drags the lyric column, so the Up and Down swipes decline
  exactly when that pan may begin (one predicate, `lyricsBrowsable`).
  `onHoldEnd` reports a hold's release so a repeat can stop. Lyric browsing
  adds no focus item: `MusicLyricsPaneView` stays non-interactive, and showing
  the controls ends browsing.
- **Do not migrate an already dual-transport surface onto the binding.** It
  changes nothing at runtime and splits a tuned interaction across two
  mechanisms. Settings reorder (grab-gated press taps + swipes) stays
  hand-rolled on purpose.
- **A handler that claims a press at the WINDOW level must gate on focus
  containment, never on `isKeyWindow`.** `MenuPressInterceptor` swizzles
  `UIWindow.sendEvent`, which is earlier than every responder and every
  gesture recognizer, so a `MenuBackHandling` handler that wrongly returns
  true kills Menu inside whatever modal is on screen. A modal presents into
  the SAME window, so `view.window?.isKeyWindow` is TRUE while it covers
  you: it is not a frontmost test. Require the focused item to be a
  descendant of your own view (a presented VC's view is added to the window,
  never to the presenter's view, so this is exact). `RootShellViewController`
  shipped without that check in `cfb44f1` and, from the carousel's below-fold
  detail, expanded a sidebar buried under the modal and returned true —
  withholding the press from the system AND from the carousel's own `.menu`
  recognizer. Because the invisible expand flipped `sidebar.isExpanded`, the
  next press took the collapse branch and worked: **every other Menu press
  did nothing at all.** `PlexHomeViewController.handleMenuBack` had the check
  from the start, which is why only the shell absorbed the press.
- **A press a presented VC declines reaches its PRESENTER's `pressesBegan`.**
  The presented VC's next responder is the presenter, so a VC that overrides
  `pressesBegan` and presents anything must open with
  `guard presentedViewController == nil else { super.pressesBegan(...); return }`
  and gate its swipe recognizers the same way. Without it, Down on the show
  page's Watched alert also scrolled `PreviewCarouselViewController` behind it.
- **The VOD player's content state has ONE press owner.**
  `PlayerContainerViewController`'s `pressesBegan`/`Ended` ("Content-state
  presses") handle Left/Right/Up/Down/Select whenever no control holds focus,
  reached from `ContentFocusAnchorView`, an invisible UIKit focus stop. Do not
  put focus back on a SwiftUI layer there (arrow presses to a focused SwiftUI
  item never reliably reached UIKit, which is why IR/CEC and clicks-only Siri
  Remotes could not skip: #212, #232, #305), and do not add a GameController
  listener for anything that also arrives as a `UIPress`:
  `RemoteInputHandler.uikitOwnsPresses` limits the player's GameController path
  to input with no `UIPress` (clickpad rotation, shoulders, X). Tap-vs-hold is
  still duration-based (`DirectionalPressDetector`); how a held IR button
  arrives (#212) still wants InputProbe field data.
- **The focus engine's occlusion test is geometric, not hit-test based.** Any
  non-hidden view with alpha above zero that sits above an item's frame makes
  that item unfocusable, even with a clear background and a `hitTest`
  override returning nil. `UIFocusDebugger.checkFocusability(for:)` names the
  occluder. The library's A–Z strip shipped full-bleed once to host its centre
  letter and silently made every grid tile unfocusable: Left from a letter
  went to the shell's edge catcher, Select and Menu did nothing. A view that
  overlays a focus surface must be exactly its own footprint, and anything
  larger (the letter indicator) must be `isHidden` before a focus request.
- **A held Up/Down hands focus to tvOS's fast-scroll index bar after ~1.5s.**
  The engine moves row by row, then focuses `_UIFocusFastScrollingIndexBarView`
  (a hidden subview of the collection, the "dots") and stops issuing focus
  moves. That hand-off bypasses `shouldUpdateFocus` and happens even under
  `indexDisplayMode = .alwaysHidden`; on this self-scrolling collection the
  system bar scrolls nothing, so focus just vanishes. `PlexHomeViewController`
  treats the hand-off as the fast-mode signal and drives the offset itself
  while the arrow stays down (`heldArrow`, `stepFastScroll`), landing on the
  centre tile on release. Do not refuse the engine's repeat moves instead:
  after the same ~1.5s it escalates past the collection to the sidebar.

### Context Menus (long-press)

**On tvOS 26, UIKit's context-menu machinery never engages** — not in this app, not in a clean-room control. A held Select press is delivered then cancelled at +0.4s and no configuration is ever requested. `UIContextMenuInteraction` / `contextMenuConfigurationForItemsAt` are dead ends; do not reach for them, and do not "fix" their absence.

The canonical menu is therefore hand-built: a plain `UILongPressGestureRecognizer` (needs a simultaneous-permissive delegate, or the collection view's own press recognizers force it to fail) feeding `TileMenuPopupViewController`, with actions built as `[[TileMenuAction]]` (inner arrays = divider-separated groups). `UIAction` is useless here — its handler can't be invoked programmatically. Builders live in `PlexHomeViewController.tileMenuSections`.

SwiftUI's `.contextMenu` *does* still work — the tvOS 26 breakage is UIKit-only. But do not reach for it on a UIKit surface: hosting each tile to get it re-introduces the per-cell `UIHostingController` the UIKit migration removed for its measured hitch cost. Nothing in the tvOS app uses it now.

**`UIButton.menu` with `showsMenuAsPrimaryAction = true` does work on tvOS 26** (verified in the tvOS 26.5 simulator, not yet on a device). Select opens the system glass menu, with checkmarks, subtitle rows and submenus, and Menu closes only the menu. Music uses it for every "..." button and for Sort and Filter (`MusicMenus.uiMenu`; Sort and Filter in `MusicBrowseViewController.refreshMenus`). Only long press needs the hand-built popup.

### Video Player Architecture

**AetherPlayer** (an adapter around AetherEngine) is the only player, used for both VOD and Live TV. It conforms to `PlayerProtocol`; video renders through the engine surface via `AetherVideoSurfaceView` (`engine.bind(view:)`), which hosts whichever layer the active backend uses. The app drives a plain `AVPlayer` only on the `hls` route (Plex server transcode). `ContentRouter.plan(...)` returns a `PlaybackPlan { primary, fallbacks }`. Canonical reference: `Docs/RIVULET_PLAYER.md`.

```
UniversalPlayerView (SwiftUI) + PlayerContainerViewController (UIKit chrome)
        │
UniversalPlayerViewModel  ← state, markers, post-video, NowPlaying, route changes
        │
   ContentRouter.plan(...) → PlaybackPlan { primary, fallbacks }
        │
        ├── .aether → AetherPlayer, rendered via AetherVideoSurfaceView (direct-play URL exists; the default)
        └── .hls    → AVPlayer on Plex server transcode (no direct-play URL, or fallback after Aether failure)

Live TV: MultiStreamViewModel instantiates AetherPlayer() per multiview slot, rendered by
         LiveMultiviewTileView through the engine surface. Up to 4 concurrent slots.
```

Key components:
- **`UniversalPlayerView`** / **`UniversalPlayerViewModel`**: SwiftUI container + state. Handles markers, post-video, route changes, NowPlaying. The player chrome itself is UIKit (`Views/Player/UIKit/`).
- **`AetherPlayer`**: `PlayerProtocol` adapter around AetherEngine. Exposes Combine publishers for state, audio/subtitle tracks, and `currentAVPlayer`. Handles HDR10+ / HLG / EAC3+JOC Atmos. `setMuted` persists across Aether's internal player swaps (used by the Live TV grid). Also owns background→foreground recovery: the engine tears its pipeline down on tvOS background and has NO tvOS foreground observer — the host must call `reloadAtCurrentPosition()` (playing user: on foreground; paused user: deferred to play(), because a reload zeroes the clock until playback starts). See `observeAppLifecycle` in AetherPlayer.
  **AetherPlayer is the only file allowed to name an AetherEngine type.** Map
  engine values to host types at the wrapper and publish those; do not widen the
  `import AetherEngine` set to reach a new engine API. `seekEvents` is the worked
  example — `AetherPlayer` maps `SeekEvent` to `SeekHoldEvent` so
  `UniversalPlayerViewModel` stays uncoupled. Putting the `switch` in the view
  model fails to compile ("enum case 'stalled' is not available due to missing
  import of defining module 'AetherEngine'"), and adding the import is the wrong
  fix.
- **`ContentRouter`**: routing decisions → `PlaybackPlan`.
- **Captions are UIKit: `CaptionOverlayView`** (`Views/Player/UIKit/`), mounted as a
  plain subview above the video and below the chrome by both
  `PlayerContainerViewController` and `LiveTVAetherPlayerViewController`. Cues come
  from the engine's publishers via `SubtitleModel`; Live TV's remote-HLS direct path
  feeds the SAME view from `AVPlayerItemLegibleOutput`. One renderer, two sources.
  Do not add a third view, and do not mount it through a `UIHostingController`: that
  applies the tvOS title-safe inset to the content, so every caption margin is
  measured against the wrong box.
- **The caption band has one bottom line, `CaptionBaseline`** (`Views/Player/Subtitles/SubtitlePlacement.swift`).
  Unplaced cues and coarse bottom-band cues rest on it and grow upward. Position
  moves it, and it never drops into the 60 pt TV-safe inset: an overscanning TV
  cropped one-line cues away and cut two-line ones when it could. Placement
  (Settings, Quick Adjust) is Below Picture by default: a two-line cue sits just
  under a letterboxed picture, or as low as the safe area allows when the bar is
  short. The picture is the aspect-fit rect (engine `videoSize`, else the copy's
  Plex dimensions; some items never report a presentation size) less black bars
  baked into the frame, which `LetterboxDetector` finds from five scrub frames
  once per file (`LetterboxCache`). Fine-positioned cues keep their position;
  bitmaps in the bottom quarter move by the band's shift; libass dialogue
  only lifts (never below the script's own margin), so Below Picture leaves ASS on the picture.
- **A centred caption is up to 85% of the screen wide** (`bandMaxWidthFraction`),
  measured against the screen, never the picture. The author's line breaks stay; a
  line wider than that wraps into lines of about equal length
  (`CaptionBoxView.balanced`). A cue authored in three or more lines rejoins at
  its own breaks into the most even two that fit (`mergedToTwoLines`), never
  across a speaker dash. ASS lines are not balanced.
- **Subtitle Size (70-150%, global) and Subtitle Margin (Standard 60 pt, Minimal
  20 pt) are Settings; Size is also in Quick Adjust.** Size scales text captions
  only (`CaptionBoxView.sizeScale`); bitmap and libass cues follow the band
  measured at 1x (`bottomPadding(forText: false)`). Margin replaces the TV-safe
  inset everywhere the band, Below Picture and Position read it. Minimal is for
  TVs showing the full picture: a 2.39 film's ~138 pt bar holds a two-line cue
  only there.
- **Below Picture centres the default band in the bar** while the rail is
  hidden (`CaptionBaseline.centredInBar`): between the picture's edge plus the
  gap and the margin, Position shifting the block. A block taller than that
  space (by more than `centredFitTolerance`, 2 pt) rests on `bottomInset`'s line
  as before. In Picture stays bottom-anchored.
- **`CaptionOverlayView` fills the screen outside the picture with black**
  (`barFills`, below every cue). Measured on Living Room (Sony A90K, Dolby
  Vision and SDR, any TV picture mode): a one-line caption alone in the bar
  under a letterboxed picture was missing from the Apple TV's output on some
  plays, while every screenshot showed it, and never once the bar held
  something that stays. Don't remove the fill because the bars already look
  black: that is the point of it.
- **Subtitle brightness is saved twice, for HDR/Dolby Vision and for SDR**
  (`SubtitleBrightness`, 50-100%, Settings and Quick Adjust). It dims text
  captions only: the text and any light edge colour, never a black outline,
  shadow or the box. PGS and libass keep their colours. The playback's range is
  `UniversalPlayerViewModel.isHDRPlayback` (a quality step is SDR).
- **ASS/SSA renders through libass**, inside `CaptionOverlayView` as `ASSOverlayView`
  (one caption renderer, now with a libass layer). VOD loads with
  `preserveASSMarkup: true`, so an ASS track's cues arrive as raw event lines
  (`Body.assEvents`). `AetherPlayer` publishes `ASSTrackSource` (header plus the
  file's `fontAttachments`) and `sourceTime(atHostTime:)`, the frame-accurate
  clock the display link renders against. libass comes from our own
  `l984-451/LibassBuild` (one static xcframework, pinned `exactVersion`); do not
  swap in swift-ass-renderer, AssKit or mpvkit binaries.
  - **Video Override decides the path.** All three `allowsContent*` true (the
    default): libass. Any pinned: plain captions in the system style, keeping
    `\an`/`\pos`, dropping drawings. libass's selective style override is NOT a
    substitute: it never touches inline tags and skips positioned events.
  - **libass's ReadOrder dedupe is off** (`ass_set_check_readorder(track, 0)`):
    real files hardcode ReadOrder 0. `ASSOverlayView` dedupes on
    start, duration and line instead.
  - **Rail and Height stepper lift dialogue through `ass_set_line_position`**,
    which libass applies to non-positioned events only.
  - **Bumping libass**: run LibassBuild's `build.sh`, tag `<libass>-<rev>` (pinned
    `0.17.5-2` today) and never move a published tag, because SwiftPM records each
    tag's revision and refuses one that changes. The module map stays in
    `Headers/Libass/`: at the `Headers` root it collides with LibDovi's in the
    shared `include/` directory.
- **The `hls` route has no app-side captions at all.** `SubtitleManager`,
  `SubtitleClockSyncController` and the SwiftUI `SubtitleOverlayView` were RPlayer's
  sidecar pipeline; `390ebec` removed RPlayer's VOD branches and took the last caller
  of `SubtitleManager.load` with it, leaving a permanently empty track feeding a view
  that rendered nothing. All deleted. On that route subtitles come from the server
  (burn-in, or the WebVTT rendition the client profile requests).
- `SubtitleParser.swift` survived that cull and is NOT dead, but nothing in it
  renders: it serves the content filter. `VTTParser` reads `text/mcf+vtt` lists
  (`ContentFilterParsers`), and all three parsers (VTT, SRT, ASS) read a title's
  external subtitle file in full so language muting works with subtitles off and on
  the `hls` route (`ContentFilterSources`). Check for the type, not the filename,
  before deleting anything here.

**Playback States** (PlayerProtocol): `.idle`, `.loading`, `.playing`, `.paused`, `.buffering`, `.ended`, `.failed`

**Playback trusts the same certificates as the Plex API session.** One rule,
`PlexCertificateDelegate.trustsUnverifiedCertificate` (IPv4 literal, `*.plex.direct`,
port 32400), is what `EngineTLS.serverTrustEvaluator` answers with in both
`AetherPlayer` adapters. AVPlayer has no trust hook, so the tvOS `hls` route goes
through `HLSTrustRelay` (a loopback relay) when system trust refuses the server.
Never send a Plex server request through `URLSession.shared`: it browses fine on
most servers and fails on the ones behind a raw-IP or private certificate (#314, #337).

#### Routing policy (VOD)
1. `ContentRouter.plan(...)` returns `PlaybackPlan { primary, fallbacks }`. Route cases: `.aether`, `.hls`.
2. `.aether` — whenever a direct-play URL is available (AetherEngine handles demux + remux + HDR internally; software-decodes AV1 / VP9 / MPEG-2 / VC-1 / MPEG-4p2). DV P7 plays as HDR10 base.
3. `.hls` — server-side transcode; primary when no direct-play URL exists, and the fallback after an Aether startup failure. `requiresVideoTranscode` codecs force a video transcode (not just remux) on this route.

#### When a transcode cannot start
- **Dolby Vision with no fallback layer (Profile 5) is never transcoded**
  (`PlexMetadata.isDolbyVisionOnly`): the router gives it Aether with no fallback,
  and no quality setting or step-down applies.
- **A quality step that won't start plays the file** (`originalPlan`), at launch and
  on Auto's step-down, unless the server itself is down.
- **A 404 for the file is never transcoded**: the transcoder reads the same
  missing file. The player re-reads the item once (`recoverFromMissingFile`):
  a new file (an upgrade, a move) plays from the same position; the same file
  or no item is `PlayerError.fileUnavailable` ("no longer available on
  <server>", no Try Again, Ways to Watch when another copy exists). Either way
  it posts `.plexDataNeedsRefresh` so lists drop the old address. Sentry gets a
  warning breadcrumb (`playback.file_missing`), never an error event: a file
  gone from a server is not an app bug. That holds when the transcode fallback
  is what fails: a failed preflight asks for the file once
  (`preflightFailureOrMissingFile`), and a 404 there is `fileUnavailable` too.
- **A server that is gone says so.** The preflight stops after two connection
  failures, or 503 on all eight polls, and an Aether 503 skips the fallback:
  `PlayerError.serverUnavailableMessage`, not "taking too long".

#### Live TV
Two layouts: What's On (`LiveBrowseViewController`, the default) and the Guide (`GuideLayoutView`). Both play through `LiveTVAetherPlayerViewController` on the VOD glass rail. Multiview (`LiveMultiviewViewController`) runs **AetherPlayer** per slot (`MultiStreamViewModel` instantiates `AetherPlayer()`, each tile binds the engine surface), up to 4 concurrent slots. HDHomeRun delivers a direct stream; DVB tuners require a Plex transcode URL with full client-profile parameters (see Plex Live TV section below).
iOS reads the same `LiveTVDataStore` and saved sources and adds sources through the same `LiveTVSourceConnector`. Dispatcharr API keys live in the Keychain (`liveTVSourceToken_<sourceId>`); the saved source JSON keeps one only if the Keychain write fails, and older plain-text keys are migrated on load.

### Audio and Subtitles on the detail page

Movie, show and episode pages carry Audio and Subtitles buttons right of Info
(`MediaDetailChromeView`, "Audio and Subtitles"). They list the tracks of the
copy selected in Ways to Watch (a show page: the episode Play would start).

- **A choice is kept twice**: in `TitleTrackChoices` (by Plex guid, as the
  track's shape: language, format, flags, plus Plex's long title to tell
  same-shape tracks apart, such as a Dubtitle beside the full English) and in
  Plex's per-part stream selection. Plex's `selected` flag cannot say Off and
  cannot be told apart from its own auto-selection, so the local copy is the
  authority. A choice made on a show page or an episode page is saved for the
  show and covers every episode: a Continue Watching card opens an episode
  page, and a pick there is meant for the show. Choices saved for one episode
  by older builds still count, and per track type the one made last wins.
- **A pick in the player is a choice too**: it is saved for the movie, or for
  an episode's show, so the next episode and the next visit keep it.
- **The player applies it at Play** (`UniversalPlayerViewModel`, tier 1b of
  `applyAudioPreference` / `applySubtitlePreference`), matched by shape then
  title on whichever copy plays, and again on every episode Up Next or
  autoplay swaps in. A saved track the copy lacks falls through.
- **Search Subtitles… is one search over three sources** (`SubtitleSearch`),
  ranked by `SubtitleRanking`: OpenSubtitles hash match, then release name
  against the file's, then downloads, then rating.
  - **Plex's own search** saves next to the media, so only on servers the
    account administers (`canAdministerServer`), never shared ones or
    restricted profiles. A download is selected by Plex's per-file selection
    and saved as the title's subtitle choice, so the new stream wins at Play.
  - **PMS answers the download PUT with 200 even when it fails.** It fetches
    the file from `metadata.provider.plex.tv<sourceKey>` afterwards and only its
    own log says that fetch got a 500 (measured on diamond and akhan mini, Nov
    2026: every stream, old and new). So `downloadFromPlex` asks the provider
    first (`plexSubtitleSourceAvailable`), takes a pick the server already lists
    by `sourceKey` (a re-pick keeps its old id), and polls past the URL cache
    for 30 s. The "didn't arrive" message is only for a server that took the
    file and never listed it.
  - **OpenSubtitles and SubSource** run on any server when their keys are in
    `Secrets` (`OpenSubtitlesClient`, `SubSourceClient`; English unless the
    subtitle preference says otherwise). OpenSubtitles gets the file's hash,
    read from the server with two 64 KiB range requests (`partBytes`). A pick
    is stored on the Apple TV per title per server (`LocalSubtitleStore`, in
    Caches: tvOS lets an app write only there and to tmp, and a save to
    Application Support failed on Living Room) and injected into the player's metadata as a sidecar
    stream whose key is a `file:` URL, after the server's own, so `TrackMerge`
    pairs it by order like any sidecar. Its stream id (from 1,900,000,000) is
    never sent to Plex. Only the aether route can draw one.
- **Results are a full page, `SubtitleResultsViewController`**, the same on
  the detail page and in the player: a row per result with the release read
  into columns (`ReleaseParser`: group, source, resolution, codec, service,
  episode or season pack, SDH, forced, Signs & Songs, Dubtitles), filters for
  source, language and type (SDH is its own column and filter choice: a forced
  or dub track can be SDH too; no Format column, nearly every result is SRT), and Match %, Match, Downloads and Rating as
  sortable headers. For an episode, results for another episode are hidden
  until Other Episodes; a pack of its season stays. A failed download stays on
  the page with the reason, focus on its row. The page swallows every press,
  so nothing reaches the player or the detail page behind it.
- **The page's `pick` closure type is `@MainActor`, and must stay so.** As a
  plain `(SubtitleCandidate) async -> String?`, Release builds corrupted the
  row while converting the callers' main-actor closures (every pick crashed on
  Living Room, never in Debug). The regression test only bites in an optimized
  build: `xcodebuild test -configuration Release ENABLE_TESTABILITY=YES …`.
- **Match % (`SubtitleMatch`) is Bazarr's idea**: an exact file hash is 100,
  another episode 0, else weighted parts of the release against the file's
  name, filled in from the server's media facts (resolution, codec, frame
  rate): release group 30 and source 18 weigh most, since timing follows the
  release; title 30 is the floor; service 7 (web files only), edition 5,
  frame rate 5 (only when the source gives one, OpenSubtitles' `fps`),
  resolution 3, codec 2. A part the file's name lacks still counts against
  the total, so a renamed file scores low rather than everything at 99. No
  source gives a subtitle's duration. Tune the weights, not per-title cases.
- **A `TileMenuPopupViewController` must always hold focus.** With no enabled
  row, focus stays on the page behind, which the popup won't let it leave,
  and Menu goes to that page, not the popup: nothing responds. The popup's
  invisible focus anchor takes focus then; don't remove it.
- **Subtitle rows name their origin** (`SubtitleLabels`): "English SDH · SRT",
  then Embedded, External file, Plex search, OpenSubtitles or SubSource,
  "Downloaded" for a search's file, and the release. `SubtitleOrigin(stream)`
  reads it from `key`, `sourceKey` and `providerTitle`.
- **With no choice, Settings → Playback → Default Subtitles decides.**
  English (the default, `EnglishSubtitleDefault`): SRT, then other English
  text, then PGS, full before forced-only, plain before SDH; none, off. Last
  Used keeps the old global memory (`TrackIntentStore`).

### Movies with several cuts

`MovieCuts` decides when a movie's copies are different cuts: two edition
titles that differ in substance (`cutKey`: "Extended" and "Extended Cut" are
one cut, "Extended Fan Cut" another), or files more than five minutes apart.
An untitled copy is not a different title.

- **Runtime is the selected file's for every owned movie**, cuts or not
  (`DetailCopySelection.selectedRuntime`, `TitleQuality.cut` on Continue Watching):
  the info line and Resume's time left follow Ways to Watch, even a minute apart.
  TMDB's runtime is only for titles on no server.
- **Only for several cuts, the cut is named after the quality**: in Ways to Watch rows
  (`VersionPicker.rowLabel(_:cut:)`), as a box in the info row, and on the
  Continue Watching tag (`TitleQuality.cut`). An untitled copy takes the name its
  same-length titled copies agree on, else its runtime.
- The card sees only its own item, so there an edition title alone counts.

### Content Filter (VOD)

A local VidAngel/ClearPlay-style filter: mute language, skip scenes, never touch the
file. Off by default (Settings → Playback → Content Filtering).
`ContentFilterManager`, owned by `UniversalPlayerViewModel`, merges three sources and
judges all of them against the user's settings at playback time:
1. **The title's own subtitle file**: the English external text stream Plex serves
   (`ContentFilterSources.transcriptStream`), fetched and scanned against
   `ProfanityDictionary` up front. It is the only language source on the `hls` route.
2. **The engine's subtitle cues**: the track on screen, or, with subtitles off and
   no other language source, an embedded English or unlabeled track the filter
   selects and reads unseen (`ContentFilterSources.silentTrack`,
   `syncSilentSubtitleRead`; no preference saved, the user's subtitles stay Off).
   Image tracks (PGS, VobSub, DVB) are read on device by `SubtitleImageReader`
   (Vision), in memory only. Aether route only.
3. **An imported MCF/EDL list** from the user's list source, the only source of
   scene skips. A folder source is searched by file name, IMDb id, then rating key.

Rules that look wrong until you know them:
- **An embedded subtitle stream cannot be fetched on its own.** It has no `key`,
  and asking PMS for one by stream id answers 501. That is why source 2 reads the
  engine's cues: the silent track is selected in the engine and never drawn. The
  engine holds one subtitle selection, so a track the user turned on always wins
  it, and the silent read only runs while theirs is Off.
- **Image cues are read ahead of the playhead**, one at a time and off the main
  thread, so a line's words are usually known before it is spoken. Text ranks
  before image and forced-only last when the silent track is picked.
- **A title with no English or unlabeled subtitle track cannot be language
  filtered**, and neither can an embedded-only title on the `hls` route. The rail
  says so instead of failing quietly (`ContentFilterSources.languageNotice`): "No
  Readable Subtitles", or "Use English Subtitles" when another language's track is
  on screen and blocks the silent read.
- **moviecontentfilter.com's `.mcf` download is not in real time.** It rescales the
  title onto 0–99:59:59.999 and leaves the player to map it back with the release's
  own start and end, which Rivulet can't know, so such a file is rejected as
  `.unsynchronized`. That site's EDL export takes the start and end and is the
  supported route. An MCF file is a full annotation, not a per-user filter, which is
  why `FilterCategory(mcfName:)` drops topics like product placement and kissing.
- **The list cache is keyed by the URLs a list would be fetched from**, not the
  rating key, so clearing or changing the source can't resurrect an old list. The
  cached copy is deleted only when every candidate answers "not found" (404/410, or
  S3's 403) or holds nothing usable; a timeout, a 5xx, a 401/429, or a page that
  isn't a filter list at all (a captive portal) leaves it in place.
- **Profanity Strength applies to profanity from every source**, imported lists
  included. EDL entries carry no severity and count as strong.
- **Only "fuck" matches inside a word.** Every other term is whole-word, because
  every other term has an innocent host ("Scunthorpe", "cocktail", romanized names).
- **The rail button pauses filtering for the current title only.** It shows only
  while filtering is on in Settings, and `reset()` clears the pause on every item.

### Top Shelf and deep links

**URL and user-activity entry points live on the SwiftUI scene and must stay
there**: `.onOpenURL` and `.onContinueUserActivity` on the `WindowGroup` in
`RivuletApp.swift`. In a scene-based app UIKit never calls the app delegate's
`application(_:open:options:)`, and it fails silently. Rivulet handled links
there for six months, and for that whole time every Top Shelf button opened the
app and did nothing else.

- **One link definition**: `Models/Shared/RivuletLink.swift` builds and parses
  `rivulet://play` and `rivulet://detail`, and is compiled into the app and the
  Top Shelf extension. Do not write the scheme, a host or a query name as a
  string anywhere else.
- `DeepLinkHandler` holds a link that arrives before the shell is ready
  (`isShellReady`: launch, the profile gate) and delivers it afterwards.
- **Verify any change by opening a link**, with the app closed and with it
  running. A clean build says nothing about whether the scene receives the URL.

```bash
xcrun simctl openurl <udid> "rivulet://detail?ratingKey=<key>"
xcrun simctl openurl <udid> "rivulet://play?ratingKey=<key>"
```

### Artwork analysis (Continue Watching, Top Shelf, Home hero)

Three surfaces read the artwork before drawing over it, and they share one
analysis. `ContinueWatchingCardCompositor.analyse` (in
`ContinueWatchingCardPlacement.swift`) turns a still into `Signals`: face boxes,
a luminance grid, and Vision's attention and objectness maps. The scoring is pure
functions over those signals in the same file (`cost`, `chooseSlot`, `choose`,
`placement`), tested without Vision in `ContinueWatchingCardCompositorTests`.

- **Continue Watching card**: `ContinueWatchingCardCompositor` builds the card
  as one image (the still filling Apple's 16:9-plus-48 pt frame under a light
  gradient; no mirrored band, which read as a smear without a title on it), once
  per still, cached by `ContinueWatchingCardCache`. The card carries no title:
  the caption under it does (the title, then `ResumeText`'s "S2 · E5 · 23 min
  left"), with a `QualityTagView` for the version that would play on the card's
  status row. The placement scoring (`goodEnoughCost`, `moveMargin`,
  `trailingCost`, the hold in `chooseSlot`) serves Top Shelf and the pause screen.
- **Top Shelf logo**: `TopShelfImageCompositor.placement` runs the same `choose`
  over its own candidate rects.
- **Home hero scrim**: `HeroScrim.strength` reads only the luminance grid under
  the text stack and darkens a bright or busy region.
- **Vision needs the CPU pin in the simulator.** The simulator can only build
  Vision's models on the CPU; without `setComputeDevice` under
  `#if targetEnvironment(simulator)` face detection fails there, `Signals.faces`
  is nil and each title stays where it started, which looks like scoring that
  does nothing.
- **Vision and drawing run on `ContinueWatchingCardCache`'s own serial queue
  (`offPool`), never in a `Task`.** On Swift's cooperative pool a few cards'
  analysis held every thread of a 3-core Apple TV (2nd-gen 4K), and image
  loads and Plex requests queued behind it: Home stayed empty on some
  launches. The simulator has the Mac's cores and never shows it.
- **Tune the weights, never special-case a title.** A bad placement is fixed in
  `subjectWeight`, `faceWeight`, `travelWeight`, `comfortableLuma` or
  `trailingCost`, with the still added as a test case. A per-title exception fixes
  one card on one server.

### Background

A backgrounded app is frozen within seconds, and a sleeping Apple TV keeps it
frozen for hours. `AppBackground` (installed in `RivuletApp.init`) is the one
list of what leaving the foreground does; the owners handle the rest (Home's
timers stop on resign-active, the VOD player pauses, Live TV closes and
releases its tuner).

- **Work that only serves the screen holds its requests over the background.**
  Run it under `ForegroundGate.$holdsInBackground.withValue(true)` (or
  `ForegroundGate.detached` in place of `Task.detached`, which drops
  task-locals). The gate cancels those requests on background and sends them
  again on return, so callers never see the failure. Home's polls, the
  multi-server Continue Watching pass, the library index, other servers'
  lookups and every TMDB request go through it. Playback reports must not:
  the player reports its position on the way out.
- **Decoded images are dropped**, and the audio session is deactivated unless
  a song is playing or a video player is up.

### English Dub Cast (animation)

The detail page's row under Cast & Crew: an animated title's English voice
actors and their characters (`Services/DubCast/`). TMDB cannot supply it: measured on 33
dubbed titles, its credits list only the Japanese cast, and words like
"English" in them are characters ("Soldier of the English Army").

- **Source: AniList's GraphQL API** (`AniListClient`), under its terms: free for
  non-commercial use, no bulk collection. One batched query per page, each
  entry cached on disk 30 days, requests spaced for the 30-a-minute limit
  (90 when AniList is not degraded) and a 429's `Retry-After` honoured. Send
  the named user agent: Cloudflare in front of it refuses generic clients (403).
- **Matching: Fribb's anime-lists** (`AnimeIDMap`), the only map from TMDB/TVDB
  to AniList. Downloaded weekly with `If-None-Match`, trimmed to the entries
  linking them. A show is several AniList entries (Attack on Titan 9): a
  season or episode page takes its season's, a show page combines them, main
  characters first, each actor once (`EnglishDubCast.combine`). A film's TMDB
  id is a list in that file (`{"movie": [129]}`), a show's a number.
- **Shown only for animation with an English audio track on some copy** on the
  servers (Ways to Watch's copies, a show's by the episode Play would start),
  and only when AniList has an English cast.
- **Actor links only on a confident TMDB match**
  (`TMDBClient.voiceActorPersonId`): one person with exactly that name and a
  role in an Animation title, else no link. TMDB marks a dub role "(voice)",
  "(English Dub)" or not at all, so the rule cannot ask for the marker.
- **Other non-English animation: The Dubbing Database** (dubdb.fandom.com,
  CC BY-SA), when AniList has no cast (`DubDatabaseClient`). TMDB and Wikidata
  have none (TMDB 0 of 28 known English voices on 21 French, Spanish and Danish
  titles; Wikidata 1 title). Its pages carry no TMDB or IMDb id, so matching is
  strict: the original's page in TMDB's original language and year, and an
  English page naming the same work (`media`, shared by both: "Miraculous
  Ladybug"). Looser matching put Sonic's and Bratz's casts on French films.
  8 of the 21 titles match, with no wrong ones. Photos and links come from TMDB
  by name (`DubActorMatcher`, the same rule as the actor links).
- **Then English Wikipedia** (CC BY-SA, `WikipediaCastClient`), matched by id:
  TMDB's `external_ids` names the Wikidata item, whose `enwiki` sitelink is the
  article. Only a rendered cast table with a Character (or Role) column and a
  column headed English is read (Arco: "Voice actor" spanning French and
  English); an unlabelled "Dub Actor" column is not, nor a list of the original
  cast. 8 of 20 measured titles have one, 4 of them dubs The Dubbing Database
  lacks (I Lost My Body, My Life as a Zucchini, Long Way North, Tad), so the two
  cover 12 of the 21. Wikimedia rate-limits (429) when busy: one request a
  second per host, `Retry-After` honoured.
- **Every source gets the app's user agent** (`EnglishDubCast.userAgent`, Fleur
  with the repo URL, as Wikimedia's policy asks).
- **Settings → Appearance → Show English Dub Cast** (`EnglishDubCast.settingKey`, on by
  default) gates the loader before anything is fetched: off, no source is asked.
- Credited on the tvOS Licenses & Legal screen (`dubCastAttribution`).

### Plex Metadata Hierarchy

For TV shows:
- **Show** (`grandparentRatingKey`) → **Season** (`parentRatingKey`) → **Episode** (`ratingKey`)
- Episode has `index` (episode number) and `parentIndex` (season number)

**Note**: Items from "Continue Watching" hub may lack parent metadata. Use `PlexNetworkManager.getMetadata()` to fetch full details.

### Watch State

`WatchProgressPolicy` is the **only** definition of "has a resume point" and
"how far in" (2% floor, 90% ceiling, one capped fraction). `MediaUserState`,
`MediaItem`, and `PlexMetadata` all delegate to it — there were once three rival
copies under the same name, two of them gating the same resume prompt with
different thresholds. Do not add a fourth: extend the policy.

Two rules that look wrong until you know them:
- **A resume point outranks the watched flag.** `PlexMetadata.isWatched` reports
  false while a rewatch is in progress, and the episode cells draw the
  progress bar *instead of* the watched glyph. Posters draw neither (a show's
  poster, and a season or episode tile wearing its show's, names the show's
  seasons, "3 Seasons", Specials aside); progress lives on the detail page.
  Where tiles list by date added, a show names its latest season that came in
  ("Season 4") instead of its year (`TitleSeasons`), and a Recently Added row
  keeps one tile per show (`RecentlyAddedRow`). A label keyed on
  `viewOffset > 0 && !isWatched` mislabels a resumable rewatch (issue #270).
  `MediaUserState.isInProgress` adds `!isPlayed` for exactly one reason: On Deck
  must advance past a finished episode.
- **Drawing a partial progress bar is a different rule** (`0 < fraction < 1`) and
  lives at the render sites on purpose. Folding it into the 90% ceiling changes
  every card.

**Changing watch state must repaint.** `.plexDataNeedsRefresh` is the live
channel; all three UIKit surfaces observe it. Post it after the server call.
`PlexDataStore.updateItemWatchStatus` and `.episodeWatchedStatusChanged` are
both **dead** (no callers / no posters), orphaned when the SwiftUI detail view
was deleted — don't revive either, and don't reintroduce optimistic Continue
Watching mutation from a shelf (reverted in `90bfd2b` for focus reasons).

### Content margin and tile grid

Every media surface (Home hero and shelves, library and watchlist grids, Search,
Discover, Person, the expanded detail with its below-fold rows and footer) rests
on one grid, measured against the Apple TV app's layout:
an **80 pt** side margin, **40 pt** between tiles, and a tile width that divides
the rest by the column count (`MediaRowMetrics.gridWidth`: 6 across = 260 for
posters and cast, 5 = 320 for Continue Watching, 4 = 410 for episodes, 3 = 560).
`MediaRowMetrics.rowLeading` is the one margin, and `tileGap` the one gap. Do not
write either number anywhere else.

- **The grid numbers are ARTWORK numbers; a cell is the lockup's frame.**
  `TVPosterView` and `TVCardView` rest their artwork short of their frame and grow
  into it on focus, so `MediaRowMetrics.Tile` derives the frame, the spacing
  between frames and the frame inset that put the artwork on the grid. Size a
  cell from `Tile.frame`, never from the artwork width.
- **The collapsed carousel card is the one exception to 80**: its content sits 160
  from the screen edge (120 card inset + 40), `PreviewCarouselGeometry.collapsedChromeInset`.
  The below-fold collection rests there untransformed and is pulled left by the
  difference on expand. Its sections set `contentInsetsReference = .none`: the
  collection's safe area changes with that pull, and a section measured from it
  moves outside the morph's clock.
- **`ShelfRowCell` shelves land on the grid exactly; the detail's episode, cast and
  trailer rails do not.** Those are orthogonal sections the focus engine scrolls:
  they rest on the margin, but a mid-rail landing is the engine's (measured: the
  focused view flush with x 1840 going right, about 80 pt past the margin coming
  back left). Insets and in-content padding do not change that; exact landings
  there mean hosting the rail the way `ShelfRowCell` does.
- Music (already at 80), Live TV (`liveLeading`, `EPGTheme.pageMargin`), Settings
  and the sidebar keep margins of their own.

### Photos

A photo library (Plex section type `photo`, Jellyfin `photos`, or `homevideos` holding at least
one photo) is a library like any other: listed in the sidebar and in Settings > Sidebar Libraries, opened by
`PhotoLibraryViewController` (`Views/Photos/UIKit/`), a stack of `PhotoGridViewController` grids
with a focusless full-screen `PhotoViewerViewController` (paging and slideshow, both remote
transports through `DirectionalInputBinding`). tvOS only.

- **Photos are `PhotoItem`, never `MediaItem`.** That is what keeps them out of Home rows,
  Search, the detail page, Continue Watching and Top Shelf. Do not map one into a `MediaItem`.
- **One seam: `PhotoProvider.photoPage(in:folder:page:)`**, adopted by extension on the Plex and
  Jellyfin providers. Every server assumption lives in `PlexPhotoProvider.swift` and
  `JellyfinPhotoProvider.swift`.
- **`visibleSidebarLibraries` lists photo libraries; `visibleMediaLibraries` does not.** The
  second feeds Home rows, hub fetches and prefetch, so widening it puts photo sections on Home.
- **Never request the original file.** Thumbnails ask the photo transcoder for a 520 px cover,
  the viewer for a fit inside 3840x2160 with no `minSize` (`minSize=1` scales to cover, so a
  portrait photo comes back larger than the screen). The transcoder applies EXIF rotation.
- **Both servers are measured (PMS 1.43.4, Jellyfin 12.1).** What Plex does:
  - An album, a photo and a clip all sit under `Metadata`. An album is `type="photo"` with a key
    ending in `/children` and carries no item count; a clip is `type="clip"`.
  - Every level is two `/library/sections/<id>/all` requests: `type=14` for its albums and
    `type=13,12` for its photos and clips, both with `parent=<album>` inside a folder. Do not
    page `/library/metadata/<album>/children`: sorted by date it puts sub-albums last.
  - At the root `type=13,12` lists only the photos loose in the root folder.
    `clusterZoomLevel=1` makes it every photo and clip in the section, sorted and paged.
  - `originallyAvailableAt` is a camera-local day: parse it in the device's zone, or the caption
    is a day early west of UTC. `addedAt` is the file's date, not the scan time.
  - HEIC files were not indexed on the test server (0 of 4): they are absent from every listing.
  - A clip's Part is the video file (the transcoder answers 500 for it): its still is the thumb.
- **What Jellyfin does:**
  - **A `homevideos` view is a photo library only when it holds a photo.** `JellyfinProvider.libraries()`
    asks each one for a count (`holdsPhotos`: `Items?parentId=<view>&recursive=true&includeItemTypes=Photo&limit=0`,
    48 bytes). None leaves it `.mixed`: the video page and its Home row, as before the photo
    feature. A failed probe fails `libraries()`, so the store keeps the previous list. A `photos` view is always a photo library, with no probe. A 12.1
    server can only create `homevideos`. The mapper stays pure (`homeVideosHoldPhotos:`).
  - Every level is two `Items` requests with `parentId`: `includeItemTypes=PhotoAlbum,Folder`
    sorted by `SortName`, first page only, and `includeItemTypes=Photo,Video` sorted
    `DateCreated,SortName` descending and paged against `TotalRecordCount`. The media request
    adds `recursive=true` at the root, which lists every photo and clip in the library.
  - **The folders request must say `recursive=false`.** With `includeItemTypes` and a library id
    the server recurses by itself: the root gains every nested album and the library's own
    physical `Folder`. Inside an album it does not.
  - A sub-folder is a `PhotoAlbum`. `RecursiveItemCount` counts its photos and clips at any
    depth. It has no image (404), so the cell keeps the folder glyph.
  - A photo's `PremiereDate` is the camera's wall clock stamped `Z`: read its first ten
    characters as a day in the device's zone. A clip's `PremiereDate`, and `DateCreated` (all a
    photo without EXIF has), are real instants. `DateCreated` arrives only with `fields=DateCreated`.
  - Images come from `Items/<id>/Images/Primary` with the item's tag and no token:
    `fillWidth=fillHeight=520` is a cover, `maxWidth=3840&maxHeight=2160` a fit. Neither
    upscales, both apply EXIF rotation. No size parameters means a full-resolution re-encode.
  - Server limits: HEIC is not indexed (0 of 4), `isFolder` is not an `/Items` parameter, and
    the legacy `X-Emby-Token` header answers 401 (the client sends `Authorization: MediaBrowser`).

### Glass UI Style

All focusable rows use consistent styling (see `Docs/DESIGN_GUIDE.md`):

```swift
// Background
.fill(isFocused ? .white.opacity(0.18) : .white.opacity(0.08))
.strokeBorder(isFocused ? .white.opacity(0.25) : .white.opacity(0.08), lineWidth: 1)

// Scale
.scaleEffect(isFocused ? 1.02 : 1.0)

// Animation
.animation(.spring(response: 0.3, dampingFraction: 0.7), value: isFocused)
```

## Common Tasks

### Presenting a Focus-Isolated Overlay

Use `fullScreenCover` — it provides automatic focus isolation without manual scope management:

```swift
.fullScreenCover(isPresented: $showOverlay) {
    MyOverlayView(isPresented: $showOverlay)
        .presentationBackground(.clear)  // See-through to content behind
}
```

In the presented view, use `@FocusState` with `.onAppear`:
```swift
@FocusState private var focusedItem: String?

.onAppear {
    focusedItem = defaultItemId
}
.onExitCommand {
    isPresented = false
}
```

### Fetching Next Episode

```swift
// Get episodes in current season
let episodes = try await networkManager.getChildren(
    serverURL: serverURL,
    authToken: authToken,
    ratingKey: metadata.parentRatingKey  // Season key
)

// Find next episode
let next = episodes.first(where: { $0.index == currentEpisodeIndex + 1 })
```

### Release Notes / Changelog

Release notes live ONLY in the `changelogs` array in
`Rivulet/Views/Components/WhatsNewView.swift` (root `CHANGELOG.md` is a stub).
iOS has its own, `IOSChangelog.entries` in `RivuletiOS/Settings/IOSWhatsNew.swift`,
keyed the same way from the `ios-vX.Y.Z-<build>` tag (sheet at launch, Account → Changelog).
Entries are keyed by build-qualified version (`"1.0.3 (65)"`), newest first.
Settings → About → Changelog renders the full history; the fresh-launch
"What's New" shows only the current build's entry.

**The build number in that key comes from the git tag, and nothing warns you
when it is wrong.** CI derives `CFBundleVersion` from the tag suffix
(`v1.0.4-74` → 74) and overwrites `CURRENT_PROJECT_VERSION`, so an entry keyed
to a build that never ships is dead. The lookup is an exact match on
`"<CFBundleShortVersionString> (<CFBundleVersion>)"`; Settings → Changelog
falls back to `changelogs.first` on a miss, but the fresh-launch What's New
gates on `features(for:) != nil` with **no fallback**, so a mismatched key
silently means no panel at all. Before CI took the number from the tag it used
`latest TestFlight build + 1`, and one build that never reached TestFlight put
every build number in git permanently one ahead — five releases shipped with
the wrong notes or none. Build 73 does not exist for that reason. Write bullets as simple,
user-facing sentences (what users get, not internal details); no em dashes.
Every AetherEngine bump gets a changelog line, and it states **only the
version** (`"Updated AetherEngine to X.Y.Z"`). Do not list what the engine
release fixes: engine internals are not the user's mental model, and a long
engine-fix paragraph crowds out the app's own notes.

### Adding Settings

Settings is **UIKit** on tvOS (the iOS app's settings are a SwiftUI Form in the Account sheet, `RivuletiOS/Settings/`). A page is a list of `SettingsRow` values built in
`Views/Settings/UIKit/SettingsPageModels.swift`; `SettingsPageViewController`
renders each one through `SettingsCell`. Add a row by adding a case to the
relevant page's builder, picking a `SettingsRow.Kind`:
- `.navigation` / `.navigationValue` - pushes another page (chevron)
- `.toggle` - On/Off toggle
- `.cycle` - cycles through options in place
- `.action` - runs a handler (supports `destructive:`)
- `.info` - read-only value
- `.option` / `.selectable` - checkmark rows on a picker page
- `.textEntry` - presents `TextEntryViewController`

Every row title renders at one size and weight; there is no per-row-kind
typography. The SwiftUI settings rows are gone (`SettingsComponents.swift` and
`UserProfileSettingsView.swift` are deleted) — do not reintroduce them.

**A row's `key:` is not wired to anything by adding the row.** Nothing reads it
for you and nothing warns you, so a toggle can look and persist perfectly while
having no effect — the state issue #260 shipped in for 16 builds, after the UIKit
migration orphaned two keys whose only reader was the deleted SwiftUI library
view. When you add or touch a row, grep its key across the repo: a single hit, in
`SettingsPageModels.swift`, means dead. The Music page was withdrawn for exactly
this (`SettingsPageModels.music` returns no rows): `musicLoudnessNormalization`,
`musicCrossfadeDuration` and `musicShowQualityBadges` had no reader. Restore a row
only with its reader. Also check the reader re-renders on
`UserDefaults.didChangeNotification` if the surface computes from the key at
snapshot/render time, and never apply a display preference where it would be
written to a cache.

**Never put a subtitle/description inside a settings row.** Rows are title-only
so the list stays scannable and the focus target stays compact. Any descriptive
copy lives in the **left-side description panel**, which is driven by
`SettingsDescriptors.swift`. Register a descriptor keyed by the row's
`focusedSettingId` with an icon, color, and a clear description. The panel
updates as the user moves focus between rows.

### Fonts

`AppTheme.Fonts` is the one definition. Libre Franklin (bundled, OFL, variable, so a
weight is an axis value) sets only descriptions, synopses, bios, details lines and
Information, Languages and Accessibility values, including long text in the info
pop-ups. Everything else is SF Pro: titles and headings, poster captions, pop-up labels
and menu choices, Settings, Music, and info boxes and card tags, whose text Libre
Franklin's metrics sit off centre. Subtitles never read `AppTheme.Fonts`: their fonts
come from `SubtitleStylePreset` and the system caption settings alone.

### Image Loading

UIKit surfaces load remote images through `ImageCacheManager` (Music: `MusicChrome.loadArtwork`).
The remaining SwiftUI views use `CachedAsyncImage`:
```swift
CachedAsyncImage(url: imageURL) { phase in
    switch phase {
    case .success(let image): image.resizable()
    case .empty: ProgressView()
    case .failure: Image(systemName: "photo")
    }
}
```

## Build & Run

One-time setup: `RivuletCore/Config/Secrets.swift` is gitignored and required for **both** app targets to compile. Copy the template and fill in real values (or leave placeholders for a build that doesn't need Sentry/TMDB/etc. to actually work):

```bash
cp RivuletCore/Config/Secrets.swift.template RivuletCore/Config/Secrets.swift
```

It lives in `RivuletCore/` rather than `Rivulet/Config/` because tvOS and iOS both start Sentry through `RivuletCore/Diagnostics/SentryStartup.swift`. The rest of `Rivulet/Config/` (`TMDBConfig`, `InsightsConfig`, `InputConfig`) is tracked, tvOS-only, and present in a fresh clone. Copying the template is the whole step: every target uses Xcode buildable-folder references (`PBXFileSystemSynchronizedRootGroup`), so files are picked up from disk and never need adding to the project. Both `RivuletApp.swift` and `RivuletiOSApp.swift` read `Secrets.sentryDSN`, so neither app compiles without it.

Two shared schemes: `Rivulet` (tvOS) and `Rivulet iOS`. No SwiftFormat is configured.

SwiftLint is configured, but **every stock rule is off** (`only_rules: [custom_rules]`
in `.swiftlint.yml`). It is not a style checker here and has no opinion about force
casts, line length, or naming. It runs four project-specific rules: no SwiftUI on a
UIKit surface, no `UIHostingController` in a cell, no UIKit context menus (dead on
tvOS 26, iOS exempt), and no `#if os(...)` in `RivuletCore/` (the platform boundary;
the regex is line-anchored so comments may discuss the directive, and it deliberately
avoids `match_kinds` — a wrong kind name silently disables a custom rule). A PR gate
runs them on Linux; there is no local hook.

```bash
swiftlint lint --strict     # or: docker run --rm -v "$PWD":/work -w /work \
                            #       ghcr.io/realm/swiftlint:0.65.0 lint --strict
```

Do not add stock rules. A full run of the default set produced 129 violations and zero
bugs: all 43 `force_cast` hits were `dequeueReusableCell(...) as! Cell` or
`layer as! CAGradientLayer` behind a `layerClass` override, and all 14 `force_try` hits
were test fixtures. The bar for a new rule is that when it fires, the response is to fix
the code rather than suppress the rule.

```bash
# Build for tvOS Simulator
xcodebuild -scheme Rivulet -destination 'platform=tvOS Simulator,name=Apple TV' build

# Build for device
xcodebuild -scheme Rivulet -destination 'platform=tvOS,name=My Apple TV' build

# Run the full unit test suite (RivuletTests, XCTest, @testable import Rivulet)
xcodebuild test -scheme Rivulet -destination 'platform=tvOS Simulator,name=Apple TV'

# Run a single test class or method
xcodebuild test -scheme Rivulet -destination 'platform=tvOS Simulator,name=Apple TV' \
  -only-testing:RivuletTests/MediaItemTests
xcodebuild test -scheme Rivulet -destination 'platform=tvOS Simulator,name=Apple TV' \
  -only-testing:RivuletTests/MediaItemTests/test_id_returnsRef
```

Most tests live in `RivuletTests/Unit/` (mirrors `Rivulet/` roughly by feature — Parsers, Playback, Player, Preferences, Services, Siri, etc.), with shared fixtures/mocks in `RivuletTests/Fixtures/`, `RivuletTests/Helpers/`, `RivuletTests/Mocks/`. A few sit at the `RivuletTests/` root (`PlexDeviceDecodingTests.swift`).

**Tests run with XCTest's Swift error observer switched off** (`RivuletTests/Helpers/XCTestErrorObservationWorkaround.m`). It binds a task-local around every test, and the app's main-actor-by-default classes then crash the host when freed on the main thread outside a task ("pointer being freed was not allocated" in `TaskLocal::StopLookupScope`), usually in whichever test was running when UIKit let go of an earlier one's views. A thrown error still fails its test, without the line that threw. If tests start crashing in `StopLookupScope` again, check that the workaround still finds its method.

**Building requires full Xcode** (not just Command Line Tools) since it's tvOS. There is still no CI test run — run tests locally. CI is split across two systems: `codemagic.yaml` archives and publishes to TestFlight on tag push (`v*` → tvOS, `ios-v*` → iOS), and `.github/workflows/` holds five workflows — the SwiftLint gate, two Claude review/mention bots, and two build checks that exist to guard the platform boundary: `build-ios.yml` compiles the `Rivulet iOS` scheme on PRs/pushes touching `RivuletCore/**`, `RivuletiOS/**`, or the project file (otherwise nothing compiles iOS between release tags), and `build-tvos-core.yml` compiles the tvOS scheme when shared code changes from the iOS side. Both are build-only; signing and archives stay on Codemagic.

**One Xcode everywhere: `codemagic.yaml`'s `xcode:` pin.** Both build checks read it, and it must equal the Xcode you build with locally (27.0 today). When you upgrade local Xcode, bump the pin in the same commit (and the checks' `runs-on` image on a major). The type checker is the reason: a newer compiler accepts expressions an older one gives up on ("unable to type-check this expression in reasonable time"), so a mismatch passes every local build and breaks CI after the push. It happened twice before the pin (`e602163`, the favorites sort in `LiveTVDataStore`).

**The Simulator does not fully mimic Apple TV**, especially for focus-engine behavior. Treat Simulator-only verification of tvOS focus/remote-input changes as provisional; say so rather than declaring it fixed.

**`Docs/` is gitignored** (untracked on purpose, `c89b52d`), though some files under it are force-added and do ship — the `superpowers/` plans and specs, and `AETHER_ENGINE_STARTUP_NOTES.md`. What is *not* in the repo is `Docs/RIVULET_PLAYER.md` and `Docs/DESIGN_GUIDE.md`, both referenced throughout this file; they live only on the maintainer's machine. The `aether-update` and `rivulet-tvos-uikit` skills referenced above are also absent — `.claude/` is gitignored with nothing force-added. If a referenced doc or skill is missing in your environment, say so and proceed carefully rather than guessing its contents.

## Multiple Plex servers

The selected server is the **main** one; every other enabled, reachable server
the account can see is reached with its own token through
`OtherServersAvailabilityChecker.enabledServers()` (`ServerAccess`: machineId,
name, URL, token, `isMain`). Each gets its own `PlexProvider`, registered with
`MediaProviderRegistry.registerAdditionalPlex` under `plex:<machineId>`, so an
item's `ref.providerID` names the server it came from.

- **The main server going down never changes which server is main.**
  `MainServerHealth` (RivuletCore) watches every request through
  `ForegroundGate.data`: a connection failure to the main server starts a 4s
  `/identity` probe; while it is down, requests to it fail at once and it is
  re-probed every 10s, posting `didChange` both ways. Home and the library pages
  say "<server> is offline. Try Search or Watchlist." (`ConnectionAlert`); Search
  asks the other servers (`otherServersSearch`); Watchlist skips main-server
  matching so titles open as TMDB pages whose Ways to Watch picks a live copy;
  a tapped main-server movie or show reroutes the same way through the saved
  library index (`LibraryGUIDIndex.lookup(ratingKey:)`); Continue Watching
  leads with the other servers' cards and marks the main server's
  "Unavailable". Only the main server's own plays wait on it
  (`PlayerPresenter`). Test with `PLOX_SIMULATE_MAIN_OFFLINE=<seconds>` (Debug):
  `SIMCTL_CHILD_PLOX_SIMULATE_MAIN_OFFLINE=180 xcrun simctl launch …`.
- **The offline popup shows once per outage, never over a player.**
  `ConnectionAlertGate` re-arms only after the server has stayed reachable for
  3 minutes (`rearmAfter`): a probe that answers for a moment mid-outage used
  to announce the same outage every minute or two. A screen that plays video
  adopts `PlaybackScreen`; while one is up the popup waits and shows once the
  player closes, if the server is still offline.
- **Settings → Servers lists each server's status** (`ServerStatusBoard`):
  green, red or gray, with when it was last checked, refreshed every second
  while the page is open. Display only: the main server's comes from
  `MainServerHealth.lastCheckedAt`, the others' from the connection race in
  `OtherServersAvailabilityChecker`. It never starts a check of its own.
- **Copies are read per server, in one request**
  (`PlexNetworkManager.getMetadataBatch`: `/library/metadata/1,2,3`, at most 10 ids,
  files, streams and cast included, no extras). `getFullMetadata` shares one
  request among concurrent askers. A 429 backs off per host (`RateLimitBackoff`).
- **Resolve an item's server with `PlexItemServer`** (`access(for:)`,
  `name(for:)`, `machineId(for:)`). `access(for:)` returns nil for a
  non-main provider that is not registered yet. It never falls back to the main
  server: same ratingKey, different title.
- **Each server keeps its own progress; Continue Watching shows a title from
  one server** (the account's own profile only,
  `PlexDataStore.refreshOtherServersContinueWatching`). `mergeContinueWatching`
  takes each title only from the server it was watched on most recently, with
  that server's own resume point or next-up episode (Plex's own On Deck, so
  its window and caught-up rules apply), one card per quality: a 4K and a
  1080p copy are two adjacent cards. No other server's card for that title,
  and nothing combined across servers; other servers' places are in Ways to
  Watch. A next-up episode has no watch time, so `CrossServerHistory` asks each
  server when it last watched the show (recent shows, else a guid lookup) and
  `decide` picks; a pass runs when the row's entries change, else every 15
  minutes. If that server has no entry, the show has no card.
  `sharingResumePoints` keeps a title's copies **on one server** at its newest
  `viewOffset`. Cached rows drop other-server cards until their provider
  registers, which is why their quality tags are never missing.
- **Progress goes to the server that played.** `PlexProgressReporter` takes
  `server:`. On stop or watched, `UniversalPlayerViewModel.syncSiblingCopies`
  writes the same position to the other copies **on the same server** only;
  other servers keep their own watch state.
- Cards, the long-press menu, the detail page's Ways to Watch and the carousel
  all name and open the item's own server.

## Key Files

| Purpose | File |
|---------|------|
| Player container (SwiftUI) | `Views/Player/UniversalPlayerView.swift` |
| Player view model | `Views/Player/UniversalPlayerViewModel.swift` |
| Player container (UIKit chrome) | `Views/Player/PlayerContainerViewController.swift` |
| Player rail UI (UIKit) | `Views/Player/UIKit/PlayerRailView.swift` |
| Rail panel (UIKit) | `Views/Player/UIKit/PlayerRailPanelView.swift` |
| Info pane content (UIKit) | `Views/Player/UIKit/PlayerInfoPaneViews.swift` |
| Player (AetherEngine adapter) | `Services/Plex/Playback/AetherPlayer.swift` |
| Live TV multiview (tiles bind the engine surface) | `Views/LiveTV/UIKit/LiveMultiviewViewController.swift` |
| Routing decisions | `Services/Plex/Playback/Pipeline/ContentRouter.swift` |
| Aether render surface | `Views/Player/Aether/AetherVideoSurfaceView.swift` |
| Music library (sidebar + browse pane) | `Views/Music/UIKit/MusicLibraryViewController.swift` |
| Music Now Playing | `Views/Music/UIKit/MusicNowPlayingViewController.swift` |
| Music shared primitives | `Views/Music/UIKit/MusicChrome.swift` |
| Music menus | `Views/Music/UIKit/MusicMenus.swift` |
| End card (caught up on a show) | `Views/Player/UIKit/EndCardOverlayView.swift` |
| English Dub Cast (animation) | `Services/DubCast/EnglishDubCast.swift` (+ AniList, Dubbing Database, Wikipedia clients) |
| Caption renderer | `Views/Player/UIKit/CaptionOverlayView.swift` |
| libass layer (ASS/SSA) | `Views/Player/UIKit/ASSOverlayView.swift` |
| Content filter sources | `Services/Plex/Playback/ContentFilter/ContentFilterSources.swift` |
| Image subtitle reader | `Services/Plex/Playback/ContentFilter/SubtitleImageReader.swift` |
| `hls` route trust relay | `Services/Plex/Playback/HLSTrustRelay.swift` |
| Navigation shell | `Views/TVNavigation/UIKit/RootShellViewController.swift` |
| Sidebar | `Views/TVNavigation/UIKit/ShellSidebarViewController.swift` |
| Sidebar rows (pure) | `Views/TVNavigation/UIKit/ShellSidebarModel.swift` |
| Launch profile picker | `Views/Components/ProfilePickerOverlay.swift` |
| Sidebar profile panel | `Views/Components/ProfileSwitcherPopup.swift` |
| `rivulet://` links | `Models/Shared/RivuletLink.swift` |
| Deep link handling | `Services/DeepLinkHandler.swift` |
| Continue Watching card | `Views/Media/UIKit/Cells/ContinueWatchingCardCompositor.swift` |
| Artwork analysis and scoring | `Views/Media/UIKit/Cells/ContinueWatchingCardPlacement.swift` |
| Home hero scrim | `Views/Media/PlexHome/UIKit/HeroScrim.swift` |
| Top Shelf logo placement | `Services/Cache/TopShelfImageCompositor.swift` |
| Focus memory | `Services/Focus/FocusMemory.swift` |
| Watch progress rule | `RivuletCore/Models/Media/WatchProgressPolicy.swift` |
| Plex star rating / favorite | `RivuletCore/Models/Plex/PlexUserRating.swift` |
| Plex API | `RivuletCore/Plex/PlexNetworkManager.swift` |
| Glass row styling | `Views/Components/GlassRowStyle.swift` |
| Settings rows / pages | `Views/Settings/UIKit/SettingsPageModels.swift` |
| Player canon docs | `Docs/RIVULET_PLAYER.md` |
| Design patterns | `Docs/DESIGN_GUIDE.md` |

## Design Philosophy

From `Docs/DESIGN_GUIDE.md`:

- **Simplicity First**: Remove rather than add. The interface should feel calm.
- **Elegant Restraint**: Subtle effects (2% scale, soft glow) over flashy ones.
- **Liquid Glass**: Translucent backgrounds with subtle borders (tvOS 26 aesthetic).
- **Subtle Motion**: Small scale effects, natural animations.
- **Invisible Complexity**: Complex features should feel simple to use.

**Design Don'ts**:
- No over-decoration (gradients, unnecessary shadows)
- No aggressive animations (bouncing, overshooting)
- No redundant icons/labels
- No "just in case" features

## PR Review Standard

Every PR review — contributor or AI-generated — requires two assessments, not one:

1. **Technical**: Will it work? Bugs, Swift 6 correctness, edge cases, regressions.
2. **Fit**: Does it belong in Rivulet? Apply these filters:
   - Does it match the design philosophy above (Simplicity First, no "just in case" features)?
   - Is this better owned by the OS/platform? (If AVPlayer / AetherEngine gets it for free, defer to the system rather than replicate.)
   - Does it add ongoing maintenance surface the project has to own?
   - Does it pull Rivulet toward a focused, calm product or away from it?

Good code that adds the wrong thing is still a no. A verdict of MERGE requires both assessments to pass.

**Re-check the head SHA immediately before posting a review**, not just before
starting one. `gh pr view N --json headRefOid,files,state,isDraft` — compare
against the SHA the review was written from. `mergeable` and the merge-base can
both be unchanged while the author has pushed a fix; a changed file count is the
visible tell. A submitted review cannot be retracted: deleting one returns 422,
and dismissing silently no-ops on a closed PR, leaving only a follow-up comment
as cleanup.

## Troubleshooting

### Focus Not Working in Overlay
UIKit surfaces (the usual case): consult the `rivulet-tvos-uikit` skill first. Two traps recur — `indexPathForPreferredFocusedView` must return a path whose cell EXISTS right now, and `setNeedsFocusUpdate` is ignored unless the requesting environment currently CONTAINS focus.

SwiftUI surfaces only:
- Use `fullScreenCover` for focus-isolated overlays (provides its own focus hierarchy)
- Set initial focus via `@FocusState` in `.onAppear`
- Use `.onExitCommand` for Menu button dismissal
- For transparent overlays, add `.presentationBackground(.clear)` to the cover content

### Video Not Shrinking/Positioning
- Check `VideoFrameState` offset values (positive = padding from top-left with `.topLeading` anchor)
- Ensure `videoFrameState` is being set to `.shrunk`

### Post-Video Not Triggering
- Check if `hasTriggeredPostVideo` flag needs resetting
- Verify credits marker detection in `checkMarkers(at:)`
- Ensure `duration > 60` for time-based trigger (45s before end)

### Plex Live TV Not Starting (DVB Tuners)
- DVB tuners (TBS cards, etc.) don't have HDHomeRun stream URLs
- They require Plex server transcode via `/video/:/transcode/universal/start.m3u8`
- The transcode URL must include comprehensive client profile parameters
- Minimal URLs will cause stream-load failures; Plex needs to know client capabilities
- See `PlexLiveTVModels.buildPlexLiveTVStreamURL()` for required parameters

## Player (AetherPlayer / AVPlayer) on tvOS

VOD is served by AetherPlayer (`aether` route, the default) or AVPlayer (`hls` route: server transcode). Live TV runs on AetherPlayer per grid slot with `LoadOptions.isLive`. AetherEngine does its own demux + HLS-fMP4 remux + HDR handling internally; Rivulet has no app-level FFmpeg layer anymore (the packages are linked transitively through AetherEngine only).

### HDR / DV
- Aether drives `AVDisplayManager.preferredDisplayCriteria` itself (host `DisplayCriteriaManager` stands down on the aether route).
- DV P5 / P8.1 play with Dolby Vision via dvh1+dvcC sample entries; DV P7 plays as HDR10 base (the localRemux P7→P8 conversion path was removed).

## Plex Discover API

The Plex Discover API uses three different hosts:
- `discover.provider.plex.tv` — watchlist CRUD (`/library/sections/watchlist/all`, `/actions/addToWatchlist`, `/actions/removeFromWatchlist`)
- `metadata.provider.plex.tv` — metadata matches (`/library/metadata/matches?type={1|2}&guid=tmdb://X`)
- `metadata-static.plex.tv` — image CDN (fully-qualified URLs, no auth needed)

| Requirement | Notes |
|------------|-------|
| Token | Must use `authToken` (account-level), NOT `selectedServerToken` |
| GUIDs | Pass `includeGuids=1` — Plex omits the `Guid` array by default |
| Pagination | `X-Plex-Container-Size` is rejected on the watchlist endpoint |
| Mutations | Resolve external GUID → discover `ratingKey` via matches endpoint first, then PUT actions |

## Plex server API gotchas

**`X-Plex-Container-Size` is ignored unless `X-Plex-Container-Start` is sent
with it.** Measured on PMS 1.43.4: `/library/recentlyAdded?X-Plex-Container-Size=1`
returned all 50 items (75KB); adding `X-Plex-Container-Start=0` returned one
(1.7KB). So a `limit:` argument that only sets the size parameter silently does
nothing, and the caller pays for the full page. `getRecentlyAdded` has shipped
that way, which is why its `start` is an optional parameter rather than always 0:
`PlexProvider.recentlyAdded` was tuned against the over-fetch, so making the
limit work would shrink its results.

**Neither `updatedAt` nor `scannedAt` on `/library/sections` detects new content.**
On the same server a section's `updatedAt` was six months stale with items added
that morning (it tracks section settings, not contents), and `scannedAt` moved on
every library at once from the scheduled scan whether or not anything was added.
The working signal is the newest item on `/library/recentlyAdded` capped with
`X-Plex-Container-Start=0&X-Plex-Container-Size=1`, keyed on ratingKey + addedAt +
`updatedAt` together, because an episode added to the season that is already
newest keeps that season's ratingKey and moves only its timestamps. `PlexDataStore`'s 30s poll
uses exactly this to decide when to refetch Home's Recently Added rows (#315).

**A listing carries at most two genres a title** (Colony: 2 of its 8), so
genre filtering must be Plex's, never the app's. Measured on the same server:
a repeated `genre=` is AND (Horror 31, Comedy 22, both 8) and a comma is OR;
episodes filter by `show.genre`, shows by `episode.resolution`; `resolution`
takes `4k`, `1080`, `720`, `480`; `/library/all` takes the same filters across
libraries; hub endpoints (`/hubs/...`) ignore every filter. `RowGridQuery`
encodes all of it for a row's View All page.

**Rows that page from Plex stop at 15 tiles** (`RowCap`) and end in a View All
tile that opens `PlexHomeViewController(mode: .rowGrid)`: the row's own key
while unsorted and unfiltered, else the library listing behind the row.

## Plex Live TV

### Stream URL Types

| Tuner Type | URL Source | Notes |
|------------|-----------|-------|
| HDHomeRun | `PlexLiveTVChannel.streamURL` | Direct stream, works out of box |
| DVB / cloud-EPG | Tune → decision handshake in `PlexLiveTVProvider.resolveStreamURL` | See below |

### Tuned-channel handshake (DVB / cloud-EPG DVRs)

Channels without a direct stream URL go through a three-step, server-authoritative flow:

1. **Tune**: `POST /livetv/dvrs/{dvr}/channels/{id}/tune?X-Plex-Session-Identifier={sid}`.
   Parse the first `key` prefixed `/livetv/sessions/` (excluding `.m3u8`) as the session
   path — some PMS variants carry NO `Media.uuid` (legacy fallback only). An HTTP 200
   with `MediaContainer.status: -1` is a FAILED tune. Also extract the first numeric
   `ratingKey` (the timeline keepalive 404s with `plex://` string keys).
2. **Decision**: `GET /video/:/transcode/universal/decision` with `path={sessionPath}`,
   `directPlay=1&directStream=1`, and the shared param set from
   `PlexLiveTVChannel.universalLiveQueryItems`. `mdeDecisionCode == 1000` → play the
   returned Part key verbatim (raw session HLS, teletext/mp2 intact — load it with
   `forceEngineDemux: true`; AVPlayer can't decode broadcast mp2/teletext). Otherwise →
   `start.m3u8` with the IDENTICAL param set.
3. **Keepalive**: PMS releases the grab on a 300s rolling timer. `PlexLiveTimelineKeepalive`
   pings `/:/timeline` every 10s (first ping delayed 3s — an immediate ping spawns a
   duplicate transcode job), `time=0&duration=0&playbackTime={ms}` (avoids the
   time-exceeds-duration 400), and sends `state=stopped` on teardown to free the tuner.
   Wired in `LiveTVAetherPlayerViewController` and per multiview slot.

`X-Plex-Client-Profile-Extra` encoding: clauses joined by raw `+`, comma lists pre-encoded
`%2C`, whole value percent-encoded once (`URLComponents` + a `"+"→"%2B"` pass). This is the
canonical form working Plex clients ship; do not "fix" it back to raw commas.

## Sentry Error Patterns

| Error | Likely Cause |
|-------|-------------|
| `FFmpeg avformat_open_input failed` | Bad stream URL, network issue, missing transcode params, or Plex returned an HTML error page instead of a stream |
| `Demuxer: no streams found` / `unsupported codec` | AetherEngine probe failure — check the engine's demux logs |
| `HLS transcode session failed` | Incomplete transcode URL parameters |
| `HTTP 500 on /hubs` | Plex server issue (not client-side) |
| `NSURLErrorDomain -999 cancelled` | User navigated away, request timeout |
| Aether/AVPlayer startup fatal → auto HLS fallback | Expected: ContentRouter falls back to `.hls` once at current playback time |

### Watchdog terminations
Sentry's heuristic reports any unexplained death of a foreground app. Installing over
a running local build counts: the release name and vendor id do not change and
devicectl attaches no debugger. `InstallStamp` drops those events; a kill with no
install still reports, tagged `install:sideloaded` or `distributed`. A rebooted device
reports nothing (the boot time differs), so a freeze needing a restart never appears.

### Performance tracing

Sampling is driven by `options.tracesSampler`, **not** a flat `tracesSampleRate`.
Transactions we deliberately measure (e.g. `live.join`) return 1.0; everything
else returns 0.05, because `enableSwizzling` otherwise emits a transaction for
every UIViewController appearance and HTTP request, and a saturated quota makes
Sentry drop spans server-side (biasing the named measurements, not just thinning
them). Add new measured transaction names to the sampler's 1.0 branch; do not
restore a flat 1.0. Start transactions through `SentryBridge.startTransaction`,
which no-ops until the SDK starts (no DSN, no SDK). The SDK never starts under XCTest
(`SentryStartup` checks `XCTestConfigurationFilePath`) or in the simulator
(`SIMULATOR_DEVICE_NAME`), so test runs send nothing. tvOS Debug builds on a
device report too, under environment `debug`.

**Never send stream URLs to Sentry.** Xtream-style IPTV paths embed credentials
(`/live/user/pass/id.ts`) and Plex URLs carry tokens. Derive a category and send
that (see `LiveJoinTelemetry`), or use `SensitiveDataRedactor.safeURLString`.
Server addresses are scrubbed too: `safeHost` turns anything but plex.tv, TMDB
and IntroDB into `[server]`. Transactions skip `beforeSend`, so `beforeSendSpan`
scrubs their HTTP spans.
