# AtelierSpeech

A removable local Swift package for offline French pronunciation on iOS 17+ and macOS 14+: attributed human vocabulary recordings via `AVAudioPlayer`, with `AVSpeechSynthesizer` for all other prompts. It has no network, restricted synthesized web audio, third-party dependencies, or app-project configuration.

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

Pass any installed French identifier to `selectVoice(identifier:)` for explicit selection, including Eddy, Jacques or Amélie; that choice takes precedence over Automatic. Pass `nil` to return to Automatic. Persist identifiers in the host, not this package; existing per-device/profile choices are not rewritten. If an explicit voice disappears, `.selectedVoiceUnavailable(identifier:)` preserves it even with an empty catalog; playback never substitutes another voice. Recovery can reinstall the selection, choose another installed voice manually, or use Automatic when an eligible France voice is installed. Human recordings remain independent of device-voice availability. Call `refreshVoices()` when returning from system settings to discover installed/downloaded voices.

## Hybrid source selection and credits

`source(for:) -> PronunciationSource` returns `.humanRecording` for an exact recorded prompt and `.deviceVoice` otherwise. Matching permits canonical Unicode composition and curly/straight apostrophe equivalence, but does not remove articles, accents, case, whitespace, or punctuation. For example, `le café` matches, while `café`, `le cafe`, and `Le café` do not; `l'eau` matches `l’eau`. Both normal pronunciation and dictation should use this same method for labels and readiness: human recordings need no installed French device voice. A nonmatch still requires an installed French voice. Replay preserves the original written prompt so trimming for device speech cannot change its source. Catalog changes do not interrupt an active human recording.

`playbackSource` retains the attempted source even after completion or failure. A known recording with missing, corrupted, undecodable, or unplayable bytes reports `.recordingUnavailable(prompt:)`; it never silently falls back to speech or relabels itself as device voice. This package does not provide a device-voice override for recorded prompts. Stop/replay/replacement invalidates both backends' stale callbacks and prevents overlapping players. The host must stop playback during navigation or lifecycle transitions as appropriate.

On native macOS, the built-in compact Thomas (French, France) voice plays at a reduced utterance volume to bring it closer to the human recordings. This does not change the device's output volume, other voices, the recordings, or playback on iOS.

The bundle contains only 47 human word recordings (38 `original` and 9 `b1-starter`, totaling 469,935 MP3 bytes) from the repository's recording/word provenance entries. Each file retains its original bytes; byte counts and SHA-256 hashes are checked before playback. Filtered recording-only provenance preserves the source, creator, license links, edits, original clip metadata, and upstream references. No Coqui, Piper, or publisher material is included. The generated exact-prompt index must stay aligned with the bundled provenance.

`FrenchPronunciation.recordingCredits` remains available to hosts as an English credit string. In that string, `(2006–2007)` refers to the package notice's copyright years (© 2006–2007), not a recording date range, and `http://shtooka.net/audio-base/fra/` is the historical source address. See bundled provenance for per-clip recording dates. Atelier presents localized credits in Settings. The [archived package notice](https://web.archive.org/web/20241229021857id_/https://packs.shtooka.net/fra-balm-voc/readme.txt) for Nicolas Vion's recordings in the Shtooka Project's Base Audio Libre de Mots Français (fra-balm-voc) identifies [CC BY 2.0 FR](https://creativecommons.org/licenses/by/2.0/fr/). Existing edits: FLAC converted to 64 kb/s mono MP3; leading and trailing silence trimmed; level normalized. Attribution does not imply endorsement. Redistribution must retain attribution, license links, and edit notices.

## One speed control

`pronounce(_:speed:)` accepts a word, example, or passage and replaces active playback. `PronunciationSpeed` is a public `Double`-backed, `CaseIterable` enum with stable factors: `.verySlow = 0.5`, `.slow = 0.75`, `.normal = 1`, `.moderatelyFast = 1.25`, `.fast = 1.5`, and `.veryFast = 2`. Each new utterance multiplies Apple's default rate by that factor and clamps the result to Apple's supported range; `.normal` is the system default. These are rate factors, not guaranteed duration multipliers: actual TTS timing and perceived speed depend on the voice and platform. Existing `pronounce(_:speed:)` and `replay(speed:)` use fixed starting speeds; `replay()` uses the last accepted text and speed with the current voice.

Hosts with a saved speed picker can pass `.requested(speed)` to `pronounce(_:speedChoice:target:)` or `replay(speedChoice:)` and call `updateRequestedPlaybackSpeed(_:)` only after a successful explicit local change. Do not forward passive preference updates. Use `.oneShot(speed)` for Slower. This preserves the initial preset during preparation; it does not prevent explicit retiming once a recording is playing. Device Voice takes the pending choice at handoff to `speak`, after any prior recording stops. The recording worker claims the pending choice after player preparation, before issuing the final rate and play calls. A change during those calls does not revise the claimed start speed; the worker acknowledges the actual starting rate for `lastSpeed`, then accepts live rate updates on the playing recording.

本机成功保存手动选定的速度后，使用 `.requested` 的请求可在播放交接前更新；不要转发被动同步的设置变化。使用 `.oneShot` 的「更慢」保持本次的起始速度。设备语音在交给语音驱动后无法变速；录音播放器在准备结束时锁定起始速度，确认开始播放后才接受播放中的变速。

Human recordings use the very same preset through `AVAudioPlayer.enableRate = true` and `rate = Float(speed.rawValue)`. Apple's supported range is 0.5–2 with pitch unchanged. The narrower `updateRecordingSpeed(_:)` only changes the current playing recording, without restarting it or changing its highlight. `replay()` remembers the latest accepted recording speed. One picker can drive both sources, but this does not guarantee a common absolute tempo or exact TTS timing.

A serial worker owns the recording player, including synchronous audio hardware preparation, start, rate updates and stop. The controller publishes a rate change only after the worker accepts it on the current player. Stop immediately invalidates the recording's callbacks; if a synchronous native call is already in flight, the worker releases the player as soon as the call returns. When switching from a recording to device speech, only that teardown has to finish before synthesis can start.

`stop()` immediately transitions to idle and invalidates callbacks. `playbackState` is `.idle`, `.preparing`, `.speaking`, or `.failed(PronunciationError)`; display the error's French `localizedDescription` and provide retry/voice-selection controls. Failures distinguish missing French voices, no eligible Automatic France voice, an unavailable explicit voice, an invalid preferred locale, empty input, no replay history, and an unexpected cancellation. Delayed callbacks cannot change the state of a stopped or replacement request.

The host owns audio-session policy, route/interruption handling, lifecycle, and voice-download guidance. Use `voiceAvailability` to distinguish an empty French catalog from an unavailable explicit selection and `canPronounce(_:)` to check either playback source. `refreshVoices()` only refreshes the catalog; it does not overwrite an active request or an attempted playback failure. The host can call it when `AVSpeechSynthesizer.availableVoicesDidChangeNotification` arrives or the app becomes active. This package does not override a shared iOS `AVAudioSession`, request microphone permissions, or attempt automatic voice downloads. Stop speech when the relevant screen/app lifecycle requires it.

## Verification

Run `swift test` from this directory for configured variant/metadata/tie-break selection, eligible France fallback, excluded-only and unavailable-policy recovery, manual override, exact source routing, missing-voice/recording failures, cross-backend replacement, recording integrity and rate construction checks. Existing muted player checks remain. These tests verify selection, state transitions, and configured rates, not spoken duration or sound quality. Build the library for an iOS destination through Xcode or compile against an iOS SDK to check platform support. Real iPhone/iPad and Mac listening checks remain necessary for pronunciation quality, preset intelligibility, speaker/headphone routing, and interruptions. A simulator build or audio callback is not proof of native-device pronunciation quality.
