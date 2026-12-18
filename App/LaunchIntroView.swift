import SwiftUI
import QuartzCore
#if os(iOS)
import UIKit
#elseif os(macOS)
import AppKit
#endif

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
        .background {
            if scenePhase == .active && presentation.isWaitingForFrame {
                LaunchIntroFrameBoundary {
                    if presentation.activeFramePassed(at: .now, animated: animated) { dismiss() }
                }
                .allowsHitTesting(false)
                .accessibilityHidden(true)
            }
        }
        .task(id: presentation.deadline) {
            let clock = ContinuousClock()
            guard let deadline = presentation.deadline, !Task.isCancelled else { return }
            // The view owns this single cancellable handoff; frame rendering never writes state.
            guard (try? await clock.sleep(until: deadline)) != nil, !Task.isCancelled else { return }
            if presentation.complete(at: clock.now) { dismiss() }
        }
        .onChange(of: scenePhase) { old, new in
            if new == .background || (old == .active && new != .active) { finish() }
        }
        .onChange(of: animated) { _, new in
            if !new, presentation.deadline != nil { finish() }
        }
    }

    private var artwork: some View {
        TimelineView(.animation(paused: scenePhase != .active || !animated || presentation.deadline == nil)) { _ in
            WelcomeCatArtwork(frame: presentation.frame(at: .now, animated: animated))
                .transaction { $0.disablesAnimations = true }
        }
    }

    private func finish() {
        if presentation.finish() { dismiss() }
    }
}

@MainActor
private struct LaunchIntroFrameBoundary {
    let onFrame: () -> Void

    func makeView() -> LaunchIntroFrameView {
        let view = LaunchIntroFrameView(frame: .zero)
        view.onFrame = onFrame
        return view
    }
}

#if os(iOS)
private typealias LaunchIntroPlatformView = UIView

extension LaunchIntroFrameBoundary: UIViewRepresentable {
    func makeUIView(context: Context) -> LaunchIntroFrameView { makeView() }
    func updateUIView(_ view: LaunchIntroFrameView, context: Context) { view.onFrame = onFrame }
    static func dismantleUIView(_ view: LaunchIntroFrameView, coordinator: ()) { view.stop() }
}
#elseif os(macOS)
private typealias LaunchIntroPlatformView = NSView

extension LaunchIntroFrameBoundary: NSViewRepresentable {
    func makeNSView(context: Context) -> LaunchIntroFrameView { makeView() }
    func updateNSView(_ view: LaunchIntroFrameView, context: Context) { view.onFrame = onFrame }
    static func dismantleNSView(_ view: LaunchIntroFrameView, coordinator: ()) { view.stop() }
}
#endif

private final class LaunchIntroFrameView: LaunchIntroPlatformView {
    var onFrame: (() -> Void)?
    private var link: CADisplayLink?
    private var attachedAt: CFTimeInterval = 0

    #if os(iOS)
    override func didMoveToWindow() {
        super.didMoveToWindow()
        start()
    }
    #elseif os(macOS)
    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        start()
    }
    #endif

    private func start() {
        stop()
        guard window != nil else { return }
        #if os(iOS)
        let link = CADisplayLink(target: self, selector: #selector(displayDidRefresh(_:)))
        #elseif os(macOS)
        let link = displayLink(target: self, selector: #selector(displayDidRefresh(_:)))
        #endif
        attachedAt = CACurrentMediaTime()
        self.link = link
        link.add(to: .main, forMode: .common)
    }

    @objc private func displayDidRefresh(_ link: CADisplayLink) {
        // timestamp describes the previous refresh, which must follow window attachment.
        guard self.link === link, link.timestamp >= attachedAt else { return }
        stop()
        onFrame?()
    }

    func stop() {
        link?.invalidate()
        link = nil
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
