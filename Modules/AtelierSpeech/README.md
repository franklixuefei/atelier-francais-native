# AtelierSpeech

A removable local Swift package for on-device French pronunciation using `AVSpeechSynthesizer` on iOS 17+ and macOS 14+. It has no network, web audio, third-party dependencies, or app-project configuration.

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

`availableVoices` contains only installed French-language voices, with identifier, name, locale, and standard/enhanced/premium quality. Automatic selection prefers the highest installed French voice quality (premium, then enhanced, then standard), favoring the exact preferred French locale only among voices of equal quality. For example, premium fr-CA wins over standard fr-FR even when fr-FR is preferred; premium fr-FR wins over premium fr-CA when fr-FR is preferred. The actual selected identifier and locale are visible to the host. It never falls back to another language. Pass an installed identifier to `selectVoice(identifier:)` for explicit selection, which takes precedence over quality and locale, or `nil` to restore automatic selection. Persist identifiers in the host, not in this package. If an explicit voice disappears, playback reports an error instead of substituting another voice. Call `refreshVoices()` when returning from system settings to discover installed/downloaded voices.

`pronounce(_:speed:)` accepts a word, example, or passage and replaces active playback. `PronunciationSpeed` is a public `Double`-backed, `CaseIterable` enum with stable factors: `.verySlow = 0.5`, `.slow = 0.75`, `.normal = 1`, `.moderatelyFast = 1.25`, `.fast = 1.5`, and `.veryFast = 2`. Each new utterance multiplies Apple's default rate by that factor and clamps the result to Apple's supported range; `.normal` is the system default. These are rate factors, not guaranteed duration multipliers: actual TTS timing and perceived speed depend on the voice and platform. The host owns the global picker and persistence; changing its selected preset alone must not restart playback or mutate the active utterance. Pass that preset to the next `pronounce(_:speed:)` or explicitly start a new replay with `replay(speed:)`. Existing `replay()` uses the last accepted text and speed with the currently selected voice. A replay with a speed override remembers the new speed for subsequent replay.

`stop()` immediately transitions to idle and invalidates callbacks. `playbackState` is `.idle`, `.preparing`, `.speaking`, or `.failed(PronunciationError)`; display the error's French `localizedDescription` and provide retry/voice-selection controls. Failures distinguish missing French voices, an unavailable explicit voice, an invalid preferred locale, empty input, no replay history, and an unexpected cancellation. Delayed callbacks cannot change the state of a stopped or replacement request.

The host owns audio-session policy, route/interruption handling, lifecycle, and voice-download guidance. This package does not override a shared iOS `AVAudioSession`, request microphone permissions, or attempt automatic voice downloads. Stop speech when the relevant screen/app lifecycle requires it. Voice quality and availability depend on device installations; higher-quality voices often need downloading in system accessibility/spoken-content voice settings. The package reports installed voices, not voices merely offered for download.

## Verification

Run `swift test` from this directory for deterministic catalog and playback tests using an injected driver, plus native `AVSpeechUtterance` construction checks for every speed preset. These tests verify selection, state transitions, and configured rates, not spoken duration or sound quality. Build the library for an iOS destination through Xcode or compile against an iOS SDK to check platform support. Real iPhone/iPad and Mac listening checks remain necessary for pronunciation quality, preset intelligibility, speaker/headphone routing, and interruptions. A simulator build or audio callback is not proof of native-device pronunciation quality.
