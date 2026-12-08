import SwiftUI

struct LaunchIntroView: View {
    let animated: Bool
    let skipLabel: String
    let dismiss: () -> Void
    @Environment(\.scenePhase) private var scenePhase
    @State private var presentation = LaunchIntroPresentation()

    var body: some View {
        Button(action: finish) {
            GeometryReader { proxy in
                let size = max(0, min(246, min(proxy.size.width, proxy.size.height) - 48))
                ZStack {
                    Rectangle().fill(.background).ignoresSafeArea()
                    artwork.frame(width: size, height: size)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .contentShape(Rectangle())
            }
        }
        .buttonStyle(.plain)
        .keyboardShortcut(.cancelAction)
        .accessibilityLabel(skipLabel)
        .accessibilityIdentifier("launch-intro.skip")
        .accessibilityHidden(!animated)
        .onChange(of: scenePhase) { old, new in
            if new == .background || (old == .active && new != .active) { finish() }
        }
        .onChange(of: animated) { _, new in
            if !new, presentation.started { finish() }
        }
    }

    private var artwork: some View {
        TimelineView(.animation(paused: scenePhase != .active)) { context in
            let now = ContinuousClock.now
            WelcomeCatArtwork(frame: presentation.frame(at: now, animated: animated))
                .transaction { $0.disablesAnimations = true }
                .onChange(of: context.date) { _, _ in
                    if presentation.displayTick(at: now, active: scenePhase == .active, animated: animated) {
                        dismiss()
                    }
                }
        }
    }

    private func finish() {
        if presentation.finish() { dismiss() }
    }
}

struct WelcomeCatArtwork: View {
    var frame: WelcomeCatReveal.Frame = .settled

    var body: some View {
        ZStack {
            ForEach(WelcomeCatReveal.Phase.allCases, id: \.self) { layer in
                let pose = frame.pose(for: layer)
                ForEach(layer.assets, id: \.self) { asset in
                    Image(decorative: asset)
                        .resizable()
                        .scaledToFit()
                        .scaleEffect(CGFloat(pose.scale), anchor: anchor(for: asset))
                        .opacity(pose.opacity)
                }
            }
        }
        .opacity(frame.artworkOpacity)
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }

    private func anchor(for asset: String) -> UnitPoint {
        // The centers of the two outlined ears in the approved SVG's shared canvas.
        switch asset {
        case "WelcomeCatLeftEar": UnitPoint(x: 0.594, y: 0.186)
        case "WelcomeCatRightEar": UnitPoint(x: 0.814, y: 0.207)
        default: .center
        }
    }
}
