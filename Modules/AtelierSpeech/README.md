# AtelierSpeech

A removable local Swift package for offline French pronunciation on iOS 17+ and macOS 14+. The product uses `AVSpeechSynthesizer` unless a deliberately supplied, verified release catalog contains an exact recording match. The current catalog is absent, so the product bundles no recordings. It has no network, third-party dependencies, or app-project configuration.

## Native integration

Add this directory as a local package dependency and link its `AtelierSpeech` product. Own one `FrenchPronunciation` instance in the host's main-actor view model or SwiftUI `@State`. Observation tracks its public read-only properties.

```swift
import AtelierSpeech
import SwiftUI

@MainActor
struct PronunciationButton: View {
    @State private var speech = FrenchPronunciation(preferredLocale: "fr-FR")

    var body: some View {
        Button("Écouter") {
            speech.pronounce("Bonjour !", speed: .normal)
        }
    }
}
```

`availableVoices` contains all installed French-language voices, with identifier, name, locale, and standard/enhanced/premium quality. The catalog remains quality-ordered with the preferred locale as a tie-break. Hosts may supply a validated `AutomaticVoicePolicy` with France locale metadata, preferred names and excluded names; the package does no policy file I/O. Within the configured locale, Automatic chooses the highest-quality eligible preferred voice, then the highest-quality eligible fallback, with deterministic metadata/identifier tie-breaks. Names match catalog metadata case-insensitively after trimming, including explicitly configured aliases; no platform-specific ID is pinned. Without a host policy, the package retains its original catalog-order default. A host with required but missing or invalid configuration must pass `.unavailable`, which disables Automatic explicitly instead of using catalog order. `automaticVoice` exposes the resolved voice for settings labels; `.noAutomaticFranceVoice` and `.automaticVoicePolicyUnavailable` distinguish no eligible installed voice from invalid configuration or an empty catalog.

Pass any installed French identifier to `selectVoice(identifier:)` for explicit selection, including Eddy, Jacques or Amélie; that choice takes precedence over Automatic. Pass `nil` to return to Automatic. Persist identifiers in the host, not this package; existing per-device/profile choices are not rewritten. If an explicit voice disappears, `.selectedVoiceUnavailable(identifier:)` preserves it even with an empty catalog; playback never substitutes another voice. Recovery can reinstall the selection, choose another installed voice manually, or use Automatic when an eligible France voice is installed. Call `refreshVoices()` when returning from system settings to discover installed/downloaded voices.

`source(for:)` returns `.humanRecording` for an exact match in the supplied catalog and `.deviceVoice` otherwise. An exact match to the historical archive alone never selects a recording. `canPronounce(_:)` succeeds for a catalog match even without a voice; other prompts require an eligible voice. Where neither is available, the host can keep text study available and offer voice setup. On native macOS, the built-in compact Thomas (France) voice retains its reduced utterance volume without changing device output volume, other voices, or playback on iOS.

## Source-only recording archive and support

SwiftPM excludes [`Sources/AtelierSpeech/Resources/Recordings`](Sources/AtelierSpeech/Resources/Recordings) from the product. The 47 historical clips and per-clip provenance remain unchanged in source; the historical exact-prompt index is used only by tests. The production composition leaves `verifiedShippingRecordings` absent until specific clips are verified for both Stores. To include a verified clip, deliberately package only the verified assets, supply their exact entries and local directory to the recording path, and provide shipped EN/zh-Hans attribution for each included clip. Settings displays that attribution, not the historical archive credits. There is no filesystem discovery or download. Matching preserves accents, articles, case, whitespace and punctuation except for canonical Unicode composition and apostrophe equivalence. The loader verifies byte count and SHA-256 and reports missing or invalid audio without silently rerouting an included match.

Historical attribution, not an app-code license: Nicolas Vion recorded the words for the Shtooka Project’s Base Audio Libre de Mots Français (fra-balm-voc). The [archived package notice](https://web.archive.org/web/20241229021857id_/https://packs.shtooka.net/fra-balm-voc/readme.txt) identifies [CC BY 2.0 FR](https://creativecommons.org/licenses/by/2.0/fr/); © 2006–2007 is the notice's copyright period, not the recording date range. One clip is dated April 21, 2008. Historical source: `http://shtooka.net/audio-base/fra/`. Existing edits: FLAC converted to 64 kb/s mono MP3, leading and trailing silence trimmed, and level normalized. No endorsement implied. Any separately cleared redistribution must retain attribution, license links and edit notices.

Release source ZIPs and tarballs made from a commit or tag omit these 47 MP3s via Git archive attributes and retain `provenance.json` and the credits. A normal Git checkout retains the original files. The archive's substituted commit marker in `.gitattributes` lets the inventory test require zero clips in an intentional export; a checkout or unmarked source copy must have all 47 clips with matching hashes. A partial inventory is invalid in either form.

## One speed control

`pronounce(_:speed:)` accepts a word, example, or passage and replaces active playback. `PronunciationSpeed` is a public `Double`-backed, `CaseIterable` enum with stable factors: `.verySlow = 0.5`, `.slow = 0.75`, `.normal = 1`, `.moderatelyFast = 1.25`, `.fast = 1.5`, and `.veryFast = 2`. Each new utterance multiplies Apple's default rate by that factor and clamps the result to Apple's supported range; `.normal` is the system default. These are rate factors, not guaranteed duration multipliers: actual TTS timing and perceived speed depend on the voice and platform. Existing `pronounce(_:speed:)` and `replay(speed:)` use fixed starting speeds; `replay()` uses the last accepted text and speed with the current voice.

Hosts with a saved speed picker can pass `.requested(speed)` to `pronounce(_:speedChoice:target:)` or `replay(speedChoice:)` and call `updateRequestedPlaybackSpeed(_:)` only after a successful explicit local change. Do not forward passive preference updates. Use `.oneShot(speed)` for Slower without changing the saved choice. Observe `canChangePlaybackSpeed` for both control availability and the save action: Device Voice uses its chosen speed from handoff until the utterance ends.

本机成功保存手动选定的速度后，使用 `.requested` 的请求可在播放交接前更新；不要转发被动同步的设置变化。「更慢」使用 `.oneShot`，不改动已保存的设置。设备语音交给播放系统后保持该速度，直至播放结束。

In the opt-in recording path, the player claims its start rate after preparation and before its final rate and play calls. The serial worker accepts live rate changes on the playing recording without restarting it, seeking, or changing the highlight, and `replay()` remembers the last acknowledged rate. Stop invalidates its callbacks immediately; a native call already in flight must return before teardown and any queued Device Voice handoff.

`stop()` immediately transitions to idle and invalidates callbacks without discarding Replay. Use `stopAndClearHistory()` at a profile boundary to discard replay and highlight state without altering voice selection. `playbackState` is `.idle`, `.preparing`, `.speaking`, or `.failed(PronunciationError)`; display the error's French `localizedDescription` and provide retry/voice-selection controls. Failures distinguish missing French voices, no eligible Automatic France voice, an unavailable explicit voice, an invalid preferred locale, empty input, no replay history, and an unexpected cancellation. Delayed callbacks cannot change the state of a stopped or replacement request.

The host owns audio-session policy, route/interruption handling, lifecycle, and voice-download guidance. Use `voiceAvailability` to distinguish an empty French catalog from an unavailable explicit selection and `canPronounce(_:)` to check either playback source. `refreshVoices()` only refreshes the catalog; it does not overwrite an active request or an attempted playback failure. The host can call it when `AVSpeechSynthesizer.availableVoicesDidChangeNotification` arrives or the app becomes active. This package does not override a shared iOS `AVAudioSession`, request microphone permissions, or attempt automatic voice downloads. Stop speech when the relevant screen/app lifecycle requires it.

## Verification

Run `swift test` here for injected voice policy and routing tests, including all 47 former matches, and the optional recording worker's injected speed and lifecycle tests. Historical byte integrity is checked from source without playback. Only separately approved local recording QA should set `ATELIER_RECORDING_AUDIO_QA=1` to exercise the retained AVAudioPlayer rate and muted start/stop cases. Inspect both real Store archives for the exact eligible resource set and corresponding attribution (no recording bundle while it is empty); a Mac SwiftPM build does not prove Xcode archive contents. Real iPhone/iPad and Mac checks remain necessary for pronunciation, highlights, speed controls, routing and interruptions.
