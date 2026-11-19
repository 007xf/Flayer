# Architecture Contract

This file is the interface contract for parallel implementation. Component owners
must implement exactly the types/signatures listed here so the Lead can wire
`AppState` without merge conflicts.

## Module ownership

| Area | Files | Owner |
|---|---|---|
| App lifecycle, state | `Sources/Flayer/App/` | Lead |
| Core (settings/localization/logging/IDs/utils) | `Sources/Flayer/Core/` | Lead |
| Playback + probing + network | `Sources/Flayer/Media/{PlaybackEngine,MediaProbe,MediaSource,Network}*.swift` | Lead |
| Effects, audio processing, capture | `Sources/Flayer/Media/{Video,Audio,Capture}/` | port-media |
| Subtitles + playlist + library + extensions + CLI | `Sources/Flayer/{Subtitles,Playlist,Library,Extensions,CLI}/` | port-content |
| UI, themes, OSD, settings views | `Sources/Flayer/UI/`, `Resources/Themes/` | port-ui |
| Resources (language, shaders) | `Sources/Flayer/Resources/{Language,Shaders}/` | Lead+port-media |

## Core contracts (Lead provides)

```swift
@MainActor final class AppState: ObservableObject {
    static let shared: AppState
    let settings: SettingsStore
    let playback: PlaybackEngine
    let playlist: PlaylistStore
    let subtitles: SubtitleController
    let library: MediaLibrary
    let effects: VideoEffectPipeline
    let audio: AudioProcessor
    let capture: CaptureService
    let extensions: ScriptExtensionHost
    let themes: ThemeManager
    ...
}
```

## Component APIs (owners must provide)

### port-media
- `VideoEffectPipeline: ObservableObject` — `init(settings: SettingsStore)`, `var configuration: VideoEffectSettings`, `func apply(to item: AVPlayerItem)`, `func makeVideoComposition(for asset: AVAsset) -> AVVideoComposition?`.
- `AudioProcessor: ObservableObject` — EQ bands (10/20-band), balance, normalize, delay, channel mapping; `func attach(to player: AVPlayer)`, `func detach()`.
- `CaptureService: ObservableObject` — snapshot PNG, record video/audio to file, screen capture via ScreenCaptureKit; `func snapshot(from player: AVPlayer) async throws -> URL`, recording start/stop with format settings.
- `Media/Video/MetalEffectLibrary.swift` — runtime Metal shader compilation + the filter catalog of the classic effect set.

### port-content
- `PlaylistStore: ObservableObject` — items, currentIndex, shuffle/repeat, add/remove/move/open-files/folder, m3u/asx/pls/wpl import/export, persistence.
- `SubtitleController: ObservableObject` — `func load(url:subtitleURL:)`, parsers for SRT/ASS/SSA/VTT/SMI/SUB/MPL2/TMP, `var cues`, current cue lookup with offset, styling settings, AI transcription via Speech.
- `MediaLibrary` — SQLite schema, scan, metadata, recent/favorites, search.
- `ScriptExtensionHost` — JavaScriptCore host implementing a subset of the classic `Host*` extension API, plugin load/unload, event dispatch.
- `CLIParser` — classic-style argv parsing with slash switches (the switch list is in `Sources/Flayer/CLI/CLIHelp.swift`).

### port-ui
- `MainPlayerWindow` / `PlayerRootView` — SwiftUI root with video surface, controls, playlist sidebar.
- `PlayerControlsView`, `PlaylistView`, `SettingsWindow` (all preference tabs), `MiniPlayerView`, `OSDView`.
- `ThemeManager: ObservableObject` + `Theme` model (colors, metrics, control layouts) representing Skins/.dsf compatibly (zip → Theme JSON fallback).
- Video surface via `NSViewRepresentable` wrapping the AVPlayerLayer from `PlaybackEngine.videoLayer`.

Keep files small; do not edit files owned by other modules. Run `swift build` to verify
your module compiles; transient errors caused by other in-flight modules are expected —
fix only your own files and report cross-module API mismatches to the Lead.
