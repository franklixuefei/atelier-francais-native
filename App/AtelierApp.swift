import SwiftUI
import AtelierSpeech
import AVFAudio
#if os(iOS)
import UIKit
#elseif os(macOS)
import AppKit
#endif

// Native continuation of Atelier: system navigation, quiet study surfaces,
// one resume action, and bilingual explanations beside original French.
@main
struct AtelierApp: App {
    @StateObject private var store: StudyStore
    @State private var pronunciation: FrenchPronunciation
    @State private var speechPreparation: SpeechPlaybackPreparation
    @StateObject private var account = AccountController(relaunchConsentStore: .system)
    @State private var appliedVoice: String?
    @State private var launchIntro = LaunchIntroClaim()

    @MainActor init() {
        let pronunciation = FrenchPronunciation(automaticVoicePolicy: AppSpeechPolicy.load())
        let speechPreparation = SpeechPlaybackPreparation {
            #if os(iOS)
            try await AppSpeechAudioSession.prepare()
            #endif
        }
        _pronunciation = State(initialValue: pronunciation)
        _speechPreparation = State(initialValue: speechPreparation)
        _store = StateObject(wrappedValue: StudyStore(onProfileChange: {
            speechPreparation.profileChanged(pronunciation)
        }))
    }

    var body: some SwiftUI.Scene {
        studyWindow
        #if os(macOS)
        Settings {
            studyEnvironment(MacSettingsPresentation().modifier(StudyErrorAlert(store: store)))
                .frame(minWidth: 460, minHeight: 540)
                .environment(\.usesStudySidebar, true)
                .task { await account.attach(store) }
        }
        #endif
    }

    private var studyWindow: some SwiftUI.Scene {
        WindowGroup { studyEnvironment(RootView(launchIntro: launchIntro)) }
        #if os(macOS)
        .defaultSize(width: 1060, height: 760)
        #endif
    }

    private func studyEnvironment<Content: View>(_ content: Content) -> some View {
        content
            .environmentObject(store)
            .environment(pronunciation)
            .environment(speechPreparation)
            .environmentObject(account)
            #if os(iOS)
            .background(WindowAppearance(colorScheme: store.preferredColorScheme)
                .allowsHitTesting(false)
                .accessibilityHidden(true))
            #else
            .preferredColorScheme(store.preferredColorScheme)
            #endif
            .tint(Color.accentColor)
            .onChange(of: store.localVoiceID, initial: true) { _, identifier in
                guard appliedVoice != identifier else { return }
                appliedVoice = identifier
                speechPreparation.cancel()
                pronunciation.selectVoice(identifier: identifier.isEmpty ? nil : identifier)
            }
    }
}

#if os(macOS)
private struct MacSettingsPresentation: View {
    @EnvironmentObject private var account: AccountController
    @StateObject private var reviewLifetime = MacSettingsReviewLifetime()

    var body: some View {
        NavigationStack { SettingsView(reviewOwner: reviewLifetime.owner) }
            .background {
                SettingsWindowAttachment { [weak reviewLifetime, weak account] window in
                    reviewLifetime?.attach(to: window) { [weak account] owner in
                        account?.settingsReviewDidClose(owner)
                    }
                }
                .allowsHitTesting(false)
                .accessibilityHidden(true)
            }
    }
}

private struct SettingsWindowAttachment: NSViewRepresentable {
    let attach: @MainActor (NSWindow) -> Void

    func makeNSView(context: Context) -> AttachmentView { AttachmentView(frame: .zero) }

    func updateNSView(_ view: AttachmentView, context: Context) {
        view.attach = attach
        if let window = view.window { attach(window) }
    }

    static func dismantleNSView(_ view: AttachmentView, coordinator: ()) {
        view.attach = nil
    }

    final class AttachmentView: NSView {
        var attach: (@MainActor (NSWindow) -> Void)?

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if let window { attach?(window) }
        }
    }
}
#endif

#if os(iOS)
private struct WindowAppearance: UIViewRepresentable {
    let colorScheme: ColorScheme?

    func makeUIView(context: Context) -> AppearanceView { AppearanceView() }

    func updateUIView(_ view: AppearanceView, context: Context) {
        let style: UIUserInterfaceStyle = switch colorScheme {
        case .dark: .dark
        case .light: .light
        default: .unspecified
        }
        view.style = style
    }

    final class AppearanceView: UIView {
        var style: UIUserInterfaceStyle = .unspecified {
            didSet { updateWindowAppearance() }
        }

        override func didMoveToWindow() {
            super.didMoveToWindow()
            updateWindowAppearance()
        }

        private func updateWindowAppearance() {
            guard let window, window.overrideUserInterfaceStyle != style else { return }
            window.overrideUserInterfaceStyle = style
        }
    }
}
#endif

private extension StudyStore {
    var preferredColorScheme: ColorScheme? {
        switch theme {
        case "dark": .dark
        case "light": .light
        default: nil
        }
    }
}

private struct StudyErrorAlert: ViewModifier {
    @ObservedObject var store: StudyStore
    var enabled = true
    #if os(macOS)
    @Environment(\.appearsActive) private var isActive
    #else
    private let isActive = true
    #endif

    func body(content: Content) -> some View {
        content.alert(store.t("Something needs attention", "需要处理"), isPresented: Binding(
            get: { enabled && isActive && store.error != nil },
            set: { if !$0 && enabled && isActive { store.error = nil } }
        )) {
            Button("OK") { store.error = nil }
        } message: {
            Text(store.error ?? "")
        }
    }
}
enum Destination: String, CaseIterable, Identifiable {
    case today, vocabulary, texts, conjugation, library, lessons, grammar, companion, settings
    static let studyDestinations: [Self] = [.vocabulary, .texts, .conjugation]
    static let studyTabs: [Self] = [.today] + studyDestinations + [.library]
    static let libraryDestinations: [Self] = [.lessons, .grammar, .companion]

    var id: String { rawValue }
    var icon: String {
        switch self {
        case .today: return "sun.max"
        case .lessons: return "map"
        case .vocabulary: return "character.book.closed"
        case .texts: return "text.book.closed"
        case .conjugation: return "pencil.line"
        case .library: return "books.vertical"
        case .grammar: return "textformat.abc"
        case .companion: return "book.closed"
        case .settings: return "gearshape"
        }
    }
    @MainActor func title(_ store: StudyStore) -> String {
        switch self {
        case .today: return store.t("Today", "今日学习")
        case .lessons: return store.t("Browse Courses", "浏览课程")
        case .vocabulary: return store.t("Vocabulary", "单词")
        case .texts: return store.t("Texts", "文本")
        case .conjugation: return store.t("Conjugation", "动词变位")
        case .library: return store.t("Library", "学习库")
        case .grammar: return store.t("Grammar Reference", "语法参考")
        case .companion: return store.t("Textbook Companion (你好法语)", "你好法语伴学")
        case .settings: return store.t("Settings", "设置")
        }
    }
    @MainActor func compactTitle(_ store: StudyStore) -> String {
        self == .companion ? store.t("Textbook Notes", "你好法语伴学") : title(store)
    }
}

private struct StudySidebarNavigationKey: EnvironmentKey {
    static let defaultValue = false
}

extension EnvironmentValues {
    var usesStudySidebar: Bool {
        get { self[StudySidebarNavigationKey.self] }
        set { self[StudySidebarNavigationKey.self] = newValue }
    }
}

private struct StudySearchButton: View {
    @EnvironmentObject private var store: StudyStore
    let action: @MainActor () -> Void

    var body: some View {
        Button { action() } label: {
            Label(store.t("Look up a word", "查词"), systemImage: "magnifyingglass")
        }
        .accessibilityIdentifier("study.search")
        .keyboardShortcut("f", modifiers: .command)
    }
}

#if os(iOS)
private typealias StudyToolbarAction = @MainActor () -> Void

private func availableStudySettingsAction(_ action: StudyToolbarAction?, sidebarVisible: Bool) -> StudyToolbarAction? {
    guard !sidebarVisible else { return nil }
    return action
}

private struct PushedStudySettingsActionKey: EnvironmentKey {
    static let defaultValue: StudyToolbarAction? = nil
}

private struct PushedStudySearchActionKey: EnvironmentKey {
    static let defaultValue: StudyToolbarAction? = nil
}

private extension EnvironmentValues {
    var openPushedStudySettings: StudyToolbarAction? {
        get { self[PushedStudySettingsActionKey.self] }
        set { self[PushedStudySettingsActionKey.self] = newValue }
    }
    var openPushedStudySearch: StudyToolbarAction? {
        get { self[PushedStudySearchActionKey.self] }
        set { self[PushedStudySearchActionKey.self] = newValue }
    }
}

private struct StudyPageToolbar: ViewModifier {
    @EnvironmentObject private var store: StudyStore
    @Environment(\.usesStudySidebar) private var usesStudySidebar
    @Environment(\.openPushedStudySettings) private var openPushedSettings
    @Environment(\.openPushedStudySearch) private var openPushedSearch
    var placement: ToolbarItemPlacement = .topBarTrailing
    var rootAction: StudyToolbarAction? = nil
    var offersSearch = false

    private var settingsAction: StudyToolbarAction? {
        guard rootAction != nil else { return openPushedSettings }
        return availableStudySettingsAction(rootAction, sidebarVisible: usesStudySidebar)
    }

    func body(content: Content) -> some View {
        content.toolbar {
            if let settingsAction {
                ToolbarItem(placement: placement) {
                    Button { settingsAction() } label: {
                        Label(Destination.settings.title(store), systemImage: Destination.settings.icon)
                            .labelStyle(.iconOnly)
                    }
                    .accessibilityIdentifier("study.settings")
                }
            }
            if offersSearch, let openPushedSearch {
                ToolbarItem(placement: .topBarTrailing) {
                    StudySearchButton(action: openPushedSearch)
                        .labelStyle(.iconOnly)
                }
            }
        }
    }
}
#endif

extension View {
    @MainActor @ViewBuilder func pushedStudyToolbar(offersSearch: Bool = true) -> some View {
        #if os(iOS)
        if ProcessInfo.processInfo.isiOSAppOnMac {
            self
        } else {
            modifier(StudyPageToolbar(offersSearch: offersSearch))
        }
        #else
        self
        #endif
    }
}

enum StudyLinkPresentation {
    case row, inline, button
}

@MainActor
func studyNavigationLink<Page: View, Label: View>(_ presentation: StudyLinkPresentation,
                                                 @ViewBuilder destination: @escaping () -> Page,
                                                 @ViewBuilder label: @escaping () -> Label) -> some View {
    #if os(macOS)
    MacStudyLink(presentation: presentation, destination: destination, label: label)
    #else
    NavigationLink(destination: destination, label: label)
    #endif
}

@MainActor
func studyLink<Page: View, Label: View>(offersSearch: Bool = true, presentation: StudyLinkPresentation = .row,
                                       @ViewBuilder destination: @escaping () -> Page,
                                       @ViewBuilder label: @escaping () -> Label) -> some View {
    studyNavigationLink(presentation, destination: { destination().pushedStudyToolbar(offersSearch: offersSearch) }, label: label)
}

@MainActor
func studyLink<Page: View>(_ title: String, offersSearch: Bool = true, presentation: StudyLinkPresentation = .row,
                           @ViewBuilder destination: @escaping () -> Page) -> some View {
    studyLink(offersSearch: offersSearch, presentation: presentation, destination: destination) { Text(title) }
}

#if os(macOS)
private final class MacStudyPage: Hashable {
    let view: @MainActor () -> AnyView

    init(_ view: @escaping @MainActor () -> AnyView) {
        self.view = view
    }

    static func == (lhs: MacStudyPage, rhs: MacStudyPage) -> Bool { lhs === rhs }
    func hash(into hasher: inout Hasher) { hasher.combine(ObjectIdentifier(self)) }
}

private struct PushMacStudyPageKey: EnvironmentKey {
    static let defaultValue: (@MainActor (MacStudyPage) -> Void)? = nil
}

private struct MacStudyStack<Content: View>: View {
    let selection: Destination
    @ViewBuilder let content: () -> Content
    @State private var path: [MacStudyPage] = []

    var body: some View {
        NavigationStack(path: $path) {
            content()
                .environment(\.macStudyPush, push)
                .navigationDestination(for: MacStudyPage.self) { page in
                    page.view().environment(\.macStudyPush, push)
                }
        }
        .onChange(of: selection) { _, _ in path.removeAll() }
    }

    private func push(_ page: MacStudyPage) { path.append(page) }
}

private extension EnvironmentValues {
    var macStudyPush: (@MainActor (MacStudyPage) -> Void)? {
        get { self[PushMacStudyPageKey.self] }
        set { self[PushMacStudyPageKey.self] = newValue }
    }
}

private struct MacStudyLink<Page: View, LinkLabel: View>: View {
    @Environment(\.macStudyPush) private var push
    let presentation: StudyLinkPresentation
    let destination: () -> Page
    let label: () -> LinkLabel

    var body: some View {
        if let push {
            // In a Mac List, selecting an already-selected row is not a new navigation action.
            let open = { push(MacStudyPage { AnyView(destination()) }) }
            switch presentation {
            case .row:
                Button(action: open) {
                    label().frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            case .inline:
                Button(action: open, label: label).buttonStyle(.link)
            case .button:
                Button(action: open, label: label)
            }
        } else {
            NavigationLink(destination: destination, label: label)
        }
    }
}
#endif

struct RootView: View {
    let launchIntro: LaunchIntroClaim
    @EnvironmentObject private var store: StudyStore
    @Environment(FrenchPronunciation.self) private var speech
    @Environment(SpeechPlaybackPreparation.self) private var speechPreparation
    @EnvironmentObject private var account: AccountController
    @Environment(\.scenePhase) private var phase
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.accessibilityVoiceOverEnabled) private var voiceOver
    @State private var appeared = false
    @State private var showingLaunchIntro = false
    @State private var welcomeReady = false
    @State private var selected: Destination? = .today
    @State private var search = false
    @State private var showingWelcome = false
    @State private var startingWelcomeStudy = false
    @State private var showingGuideWords = false
    @State private var studyDate = StudyPlanner.dateKey()
    #if os(iOS)
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @State private var selectedStudyTab: Destination = .today
    @State private var libraryPath: [Destination] = []
    @State private var legacyColumnVisibility: NavigationSplitViewVisibility = .all
    @State private var showingSettings = false
    @State private var settingsRequestsStudy = false
    @State private var settingsUsesSidebar = false
    #endif
    var body: some View {
        Group {
            if store.curriculum == nil {
                ContentUnavailableView("Course could not be opened", systemImage: "exclamationmark.triangle",
                                       description: Text(store.error ?? "Restore course.json from the source project."))
            } else {
                #if os(macOS)
                splitNavigation
                #else
                mobileStudyNavigation
                #endif
            }
        }
        .disabled(showingLaunchIntro && animatesLaunchIntro)
        .accessibilityHidden(showingLaunchIntro && animatesLaunchIntro)
        #if os(macOS)
        .toolbar(showingLaunchIntro ? .hidden : .automatic, for: .windowToolbar)
        #endif
        .overlay {
            if showingLaunchIntro {
                LaunchIntroView(animated: animatesLaunchIntro, skipLabel: store.t("Skip", "跳过"),
                                dismiss: finishLaunchIntro)
                    .transition(.identity)
            }
        }
        .modifier(StudyErrorAlert(store: store, enabled: presentsRootErrors))
        .sheet(isPresented: $search) {
            studySheet {
                NavigationStack { SearchView() }
                    .desktopSheetMinimum(width: 320, height: 440)
            }
        }
        .sheet(isPresented: $showingWelcome, onDismiss: continueAfterWelcome) {
            studySheet {
                NavigationStack {
                    QuickStartView(onStart: {
                        startingWelcomeStudy = true
                        showingWelcome = false
                    })
                }
                .desktopSheetMinimum(width: 500, height: 490)
            }
            .environment(\.usesStudySidebar, welcomeUsesSidebar)
            #if os(iOS)
            .presentationDetents([.large])
            #endif
        }
        #if os(iOS)
        .sheet(isPresented: $showingSettings, onDismiss: openRequestedStudy) {
            studySheet {
                NavigationStack {
                    SettingsView().toolbar {
                        ToolbarItem(placement: .cancellationAction) {
                            Button(store.t("Done", "完成")) { showingSettings = false }
                        }
                    }
                }
            }
            .environment(\.usesStudySidebar, settingsUsesSidebar)
            .environment(\.startWordCardsFromGuide, {
                settingsRequestsStudy = true
                showingSettings = false
            })
        }
        #endif
        .onChange(of: phase) { _, new in
            if new == .active {
                speech.refreshVoices()
                refreshStudyDay(force: true)
                #if os(iOS)
                Task { await account.refresh() }
                #endif
            } else { speechPreparation.stop(speech) }
        }
        .onAppear {
            if launchIntro.claim() { showingLaunchIntro = true }
            appeared = true
            showFirstLaunchWelcome()
        }
        .task {
            await account.attach(store) {
                guard !Task.isCancelled else { return }
                welcomeReady = true
                showFirstLaunchWelcome()
            }
        }
        .onChange(of: store.replica.entries) { _, _ in account.schedule() }
        .onReceive(NotificationCenter.default.publisher(for: AVSpeechSynthesizer.availableVoicesDidChangeNotification)
            .receive(on: RunLoop.main)) { _ in
            speech.refreshVoices()
        }
        .onReceive(NotificationCenter.default.publisher(for: .NSCalendarDayChanged)
            .receive(on: RunLoop.main)) { _ in refreshStudyDay() }
        .onReceive(Timer.publish(every: 60, on: .main, in: .common).autoconnect()) { _ in
            refreshStudyDay()
        }
        #if os(iOS)
        .onReceive(NotificationCenter.default.publisher(for: AppSpeechAudioSession.interruptionNotification)
            .receive(on: DispatchQueue.main)) { _ in speechPreparation.stop(speech) }
        .onReceive(NotificationCenter.default.publisher(for: AVAudioSession.routeChangeNotification)
            .receive(on: DispatchQueue.main)) { notification in
            if let reason = notification.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt,
               reason == AVAudioSession.RouteChangeReason.oldDeviceUnavailable.rawValue {
                speechPreparation.stop(speech)
            }
        }
        #endif
    }

    private func studySheet<Content: View>(@ViewBuilder content: () -> Content) -> some View {
        content()
            .modifier(StudyErrorAlert(store: store))
            .environmentObject(store)
            .environment(speech)
            .environment(speechPreparation)
            .environmentObject(account)
    }

    #if os(iOS)
    private func openRequestedStudy() {
        guard settingsRequestsStudy else { return }
        settingsRequestsStudy = false
        openGuideWords()
    }
    #endif

    private var presentsRootErrors: Bool {
        #if os(iOS)
        !showingLaunchIntro && !search && !showingSettings && !showingWelcome
        #else
        !showingLaunchIntro && !search && !showingWelcome
        #endif
    }

    private var animatesLaunchIntro: Bool { !reduceMotion && !voiceOver }

    private func finishLaunchIntro() {
        guard showingLaunchIntro else { return }
        showingLaunchIntro = false
        showFirstLaunchWelcome()
    }

    private func showFirstLaunchWelcome() {
        guard appeared, welcomeReady, presentsRootErrors else { return }
        welcomeReady = false
        if store.claimFirstLaunchWelcome() { showingWelcome = true }
    }

    private var welcomeUsesSidebar: Bool {
        #if os(macOS)
        true
        #else
        if #available(iOS 27.1, *) { return settingsUsesSidebar }
        return usesLegacyMobileSidebar
        #endif
    }

    private func continueAfterWelcome() {
        guard startingWelcomeStudy else { return }
        startingWelcomeStudy = false
        openGuideWords()
    }

    private func openGuideWords() {
        selected = .today
        #if os(iOS)
        selectedStudyTab = .today
        #endif
        showingGuideWords = store.plan?.words.isEmpty == false
    }

    private func refreshStudyDay(force: Bool = false) {
        let date = StudyPlanner.dateKey()
        guard force || date != studyDate else { return }
        do {
            try store.ensureDay()
            studyDate = date
        } catch { store.error = error.localizedDescription }
    }

    private var splitNavigation: some View {
        #if os(macOS)
        let adaptsLibraryLabels = true
        #else
        let adaptsLibraryLabels = false
        #endif
        return NavigationSplitView {
            studySidebar(adaptsLibraryLabels: adaptsLibraryLabels)
                .navigationSplitViewColumnWidth(min: 190, ideal: 220)
        } detail: {
            #if os(macOS)
            MacStudyStack(selection: selected ?? .today) { screen(selected ?? .today) }
            #else
            NavigationStack { screen(selected ?? .today) }
            #endif
        }
        .environment(\.usesStudySidebar, true)
    }

    private func studySidebar(adaptsLibraryLabels: Bool = false) -> some View {
        List(selection: $selected) {
            Section(store.t("Daily study", "每日学习")) {
                sidebarLink(.today)
            }
            Section(store.t("Study activities", "学习活动")) {
                ForEach(Destination.studyDestinations) { destination in
                    sidebarLink(destination)
                }
            }
            Section(Destination.library.title(store)) {
                ForEach(Destination.libraryDestinations) { destination in
                    sidebarLink(destination, adaptsLabel: adaptsLibraryLabels)
                }
            }
            Section(appSidebarTitle) {
                #if os(macOS)
                SettingsLink {
                    settingsLabel
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                #elseif os(iOS)
                Button { openSettings(fromSidebar: true) } label: { settingsLabel }
                #endif
            }
        }
        .navigationTitle("Atelier français")
    }

    private func sidebarLink(_ destination: Destination, adaptsLabel: Bool = false) -> some View {
        let title = destination.title(store)
        return NavigationLink(value: destination) {
            if adaptsLabel, let shortTitle = compactSidebarTitle(destination) {
                ViewThatFits(in: .horizontal) {
                    Label(title, systemImage: destination.icon).fixedSize()
                    Label(shortTitle, systemImage: destination.icon).fixedSize(horizontal: false, vertical: true)
                }
                .accessibilityLabel(Text(title))
            } else {
                Label(title, systemImage: destination.icon)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private func compactSidebarTitle(_ destination: Destination) -> String? {
        switch destination {
        case .grammar: return store.t("Grammar", "语法")
        case .companion: return destination.compactTitle(store)
        default: return nil
        }
    }

    private var appSidebarTitle: String { store.t("App", "应用") }

    private var settingsLabel: some View {
        Label(Destination.settings.title(store), systemImage: Destination.settings.icon)
    }

    #if os(iOS)
    private var usesLegacyMobileSidebar: Bool { UIDevice.current.userInterfaceIdiom == .pad }

    private var pushedSettingsAction: StudyToolbarAction? {
        guard !ProcessInfo.processInfo.isiOSAppOnMac else { return nil }
        return { openSettings(fromSidebar: false) }
    }

    private var pushedSearchAction: StudyToolbarAction? {
        guard !ProcessInfo.processInfo.isiOSAppOnMac else { return nil }
        return { openSearch() }
    }

    private var mobileStudyNavigation: some View {
        Group {
            if #available(iOS 27.1, *) {
                adaptiveStudyNavigation
            } else if usesLegacyMobileSidebar && ProcessInfo.processInfo.isiOSAppOnMac {
                splitNavigation
            } else if usesLegacyMobileSidebar {
                legacyStudyNavigation
            } else {
                TabView(selection: $selectedStudyTab) {
                    ForEach(Destination.studyTabs) { destination in
                        studyStack(destination)
                            .tabItem { studyTabLabel(destination) }
                            .tag(destination)
                    }
                }
                .environment(\.openPushedStudySettings, pushedSettingsAction)
            }
        }
        .environment(\.openPushedStudySearch, pushedSearchAction)
    }

    private var legacyStudyNavigation: some View {
        // Use tiled columns when the sidebar is shown; compact layouts still collapse.
        let hasLeadingColumn = legacyColumnVisibility == .all || legacyColumnVisibility == .doubleColumn
        let sidebarVisible = horizontalSizeClass == .regular && hasLeadingColumn
        let settingsAction: StudyToolbarAction? = availableStudySettingsAction(pushedSettingsAction, sidebarVisible: sidebarVisible)
        // Resolve the app-owned instances before the legacy detail host creates any pushes.
        let activityServices = LegacyTodayActivityServices(store: store, speech: speech, preparation: speechPreparation)
        return NavigationSplitView(columnVisibility: $legacyColumnVisibility) {
            studySidebar(adaptsLibraryLabels: true)
                .navigationBarTitleDisplayMode(.inline)
                .navigationSplitViewColumnWidth(min: 200, ideal: 280, max: 320)
        } detail: {
            NavigationStack {
                screen(selected ?? .today, legacyActivityServices: activityServices)
                    .pushedStudyToolbar(offersSearch: false)
            }
        }
        .navigationSplitViewStyle(.balanced)
        .environment(\.usesStudySidebar, true)
        .environment(\.openPushedStudySettings, settingsAction)
    }

    // Keep the five stacks mounted in the same TabView when the system changes its bar placement.
    @available(iOS 27.1, *)
    private var adaptiveStudyNavigation: some View {
        TabView(selection: $selectedStudyTab) {
            ForEach(Destination.studyTabs) { destination in
                Tab(value: destination) {
                    StudyTabContext(isSelected: selectedStudyTab == destination,
                                    openPushedSettings: pushedSettingsAction,
                                    onSidebarChange: { settingsUsesSidebar = $0 }) {
                        studyStack(destination)
                    }
                } label: {
                    studyTabLabel(destination)
                }
            }
        }
        .tabViewStyle(.sidebarAdaptable)
        .defaultTabBarPlacement(horizontalSizeClass == .regular ? .sidebar : .tabBar)
        .defaultAdaptableTabBarPlacement(.sidebar)
        .tabViewSidebarFooter {
            let usesCompactTitles = UIDevice.current.userInterfaceIdiom == .pad
                && !ProcessInfo.processInfo.isiOSAppOnMac && dynamicTypeSize.isAccessibilitySize
            VStack(alignment: .leading, spacing: 12) {
                VStack(alignment: .leading, spacing: 4) {
                    sidebarFooterHeading(Destination.library.title(store))
                    ForEach(Destination.libraryDestinations) { destination in
                        let title = destination.title(store)
                        let shortTitle = usesCompactTitles ? compactSidebarTitle(destination) : nil
                        Button {
                            if libraryPath.first != destination { libraryPath = [destination] }
                            selectedStudyTab = .library
                        } label: {
                            Label(shortTitle ?? title, systemImage: destination.icon)
                                .fixedSize(horizontal: false, vertical: true)
                                .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel(Text(title), isEnabled: shortTitle != nil)
                    }
                }
                .accessibilityElement(children: .contain)
                VStack(alignment: .leading, spacing: 4) {
                    sidebarFooterHeading(appSidebarTitle)
                    Button {
                        openSettings(fromSidebar: true)
                    } label: {
                        settingsLabel
                            .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
                .accessibilityElement(children: .contain)
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 12)
        }
    }

    private func sidebarFooterHeading(_ title: String) -> some View {
        Text(title)
            .font(.footnote).foregroundStyle(.secondary)
            .accessibilityAddTraits(.isHeader)
    }

    private func studyTabLabel(_ destination: Destination) -> some View {
        let title: String
        let icon: String
        switch destination {
        case .today: (title, icon) = (store.t("Today", "今日"), destination.icon)
        case .vocabulary: (title, icon) = (store.t("Words", "单词"), destination.icon)
        case .texts: (title, icon) = (store.t("Texts", "文本"), "book")
        case .conjugation: (title, icon) = (store.t("Verbs", "动词"), destination.icon)
        default: (title, icon) = (destination.title(store), destination.icon)
        }
        return Label(title, systemImage: icon)
    }

    @ViewBuilder private func studyStack(_ destination: Destination) -> some View {
        if destination == .library {
            NavigationStack(path: $libraryPath) {
                studyTabRoot(.library)
                    .navigationDestination(for: Destination.self) { screen($0).pushedStudyToolbar(offersSearch: false) }
            }
        } else {
            NavigationStack { studyTabRoot(destination) }
        }
    }

    private func studyTabRoot(_ destination: Destination) -> some View {
        screen(destination).modifier(StudyPageToolbar(placement: .topBarLeading, rootAction: {
            openSettings(fromSidebar: false)
        }))
    }

    private func openSettings(fromSidebar: Bool) {
        settingsUsesSidebar = fromSidebar
        showingSettings = true
    }

    @available(iOS 27.1, *)
    private struct StudyTabContext<Content: View>: View {
        @Environment(\.tabBarPlacement) private var tabBarPlacement
        let isSelected: Bool
        let openPushedSettings: StudyToolbarAction?
        let onSidebarChange: (Bool) -> Void
        @ViewBuilder let content: () -> Content

        var body: some View {
            let usesSidebar = tabBarPlacement == .sidebar
            let settingsAction: StudyToolbarAction? = availableStudySettingsAction(openPushedSettings, sidebarVisible: usesSidebar)
            content()
                .environment(\.usesStudySidebar, usesSidebar)
                .environment(\.openPushedStudySettings, settingsAction)
                .onChange(of: isSelected, initial: true) { _, selected in
                    if selected { onSidebarChange(usesSidebar) }
                }
                .onChange(of: usesSidebar) { _, visible in
                    if isSelected { onSidebarChange(visible) }
                }
        }
    }
    #endif

    private func openSearch() { search = true }

    private func screen(_ destination: Destination, legacyActivityServices: LegacyTodayActivityServices? = nil) -> some View {
        Group {
            switch destination {
            case .today:
                TodayView(legacyActivityServices: legacyActivityServices).navigationDestination(isPresented: $showingGuideWords) {
                    todayActivityDestination(.vocab, showsWordCardHint: true, services: legacyActivityServices)
                }
            case .library: libraryLanding
            case .lessons: LessonsView()
            case .vocabulary: VocabularyView()
            case .texts: TextsView()
            case .conjugation: ConjugationView()
            case .grammar: GrammarView()
            case .companion: CompanionView()
            case .settings: SettingsView()
            }
        }
        .pronunciationToolbar()
        .toolbar {
            ToolbarItem {
                StudySearchButton(action: openSearch)
            }
        }
    }

    private var libraryLanding: some View {
        List(Destination.libraryDestinations) { destination in
            NavigationLink(value: destination) {
                Label(destination.compactTitle(store), systemImage: destination.icon)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .navigationTitle(Destination.library.title(store))
    }
}

private struct LegacyTodayActivityServices {
    let store: StudyStore
    let speech: FrenchPronunciation
    let preparation: SpeechPlaybackPreparation
}

@MainActor @ViewBuilder
private func todayActivityDestination(_ activity: Activity, showsWordCardHint: Bool = false,
                                      services: LegacyTodayActivityServices?) -> some View {
    let destination = ActivityView(activity: activity, showsWordCardHint: showsWordCardHint)
        .pushedStudyToolbar()
    if let services {
        destination
            .environmentObject(services.store)
            .environment(services.speech)
            .environment(services.preparation)
    } else {
        destination
    }
}

private struct TodayView: View {
    private let legacyActivityServices: LegacyTodayActivityServices?
    @EnvironmentObject private var store: StudyStore
    @EnvironmentObject private var account: AccountController
    @Environment(\.dynamicTypeSize) private var typeSize
    #if !os(macOS)
    @Environment(\.colorScheme) private var colorScheme
    #endif
    #if os(iOS)
    @State private var lessonDestination: LessonDestination?
    @State private var resumeDestination: Activity?

    private enum LessonDestination: Hashable {
        case nextLesson, studyPath, switchToday
    }
    #endif

    init(legacyActivityServices: LegacyTodayActivityServices?) {
        self.legacyActivityServices = legacyActivityServices
    }

    var body: some View {
        GeometryReader { geometry in
          ScrollView {
            VStack(alignment: .leading, spacing: 32) {
            if let plan = store.plan {
                VStack(alignment: .leading, spacing: 10) {
                    #if os(iOS)
                    HStack(alignment: .top, spacing: 8) {
                        lessonTitle(plan)
                            .fixedSize(horizontal: false, vertical: true)
                            .frame(maxWidth: .infinity, alignment: .leading)
                        lessonMenu
                    }
                    #else
                    lessonTitle(plan)
                    #endif
                    Text((store.availablePaths.first { $0.id == plan.pathID }?.label.text(store.language) ?? "") + " · " + plan.lesson.level)
                        .font(.subheadline).foregroundStyle(.secondary)
                    Text(plan.lesson.topic.text(store.language)).foregroundStyle(.secondary)
                }
                let columns = geometry.size.width >= minimumStudyColumnsWidth && !typeSize.isAccessibilitySize
                let layout = columns ? AnyLayout(HStackLayout(alignment: .top, spacing: 40))
                    : AnyLayout(VStackLayout(alignment: .leading, spacing: 32))
                layout {
                    resumeCue(plan).frame(maxWidth: .infinity, alignment: .leading)
                    activityPlan(plan).frame(maxWidth: .infinity, alignment: .leading)
                }
                #if os(macOS)
                if let assignment = store.assignment, !plan.remainingWords.isEmpty {
                    LearnMoreTodayButton(assignment: assignment, remaining: plan.remainingWords.count)
                }
                todayChoices()
                if !store.hasWork && store.dayPlans.allSatisfy({ $0.date == plan.date }) {
                    studyLink(store.t("Choose a starting path", "选择起始学习路径"), presentation: .inline) { LessonsView() }
                }
                #endif
            } else if store.todayAlternatives.count > 1 {
                #if os(iOS)
                ChooseNextLessonLink()
                #endif
                todayChoices()
            } else {
                VStack(alignment: .leading, spacing: 16) {
                    ContentUnavailableView(store.t("This path is finished", "这条路径已学完"), systemImage: "checkmark.seal",
                                           description: Text(store.t("Choose another path for your next study day.", "选择下个学习日的路径。")))
                    #if os(iOS)
                    ChooseNextLessonLink()
                    #endif
                    studyLink(store.t("Browse learning paths", "浏览学习路径"), presentation: .inline) { LessonsView() }
                }
            }
            #if os(macOS)
            Divider()
            #endif
            VStack(alignment: .leading, spacing: 16) {
                #if os(iOS)
                Divider()
                #endif
                Text(store.t("Extra practice", "额外练习")).font(.headline)
                Text(store.t("Browse resources or practise outside today's plan.", "浏览学习资料，或进行今日计划之外的练习。"))
                    .font(.subheadline).foregroundStyle(.secondary)
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 24) { libraryLinks }.fixedSize(horizontal: true, vertical: false)
                    VStack(alignment: .leading, spacing: 16) { libraryLinks }
                }
            }
            Text(store.t("Missed days advance one lesson, not one lesson per missed date.",
                         "跳过多日也只前进一课。"))
                .font(.footnote).foregroundStyle(.secondary)
            if account.configured {
                Text(store.syncMessage).font(.footnote).foregroundStyle(.secondary)
            }
            }
            .padding(geometry.size.width > 700 ? 36 : 24)
            .frame(maxWidth: 1120, alignment: .leading)
            .frame(maxWidth: .infinity, alignment: .center)
          }
        }
        .navigationTitle(store.t("Today", "今日学习"))
        #if os(iOS)
        .navigationDestination(item: $lessonDestination) { destination in
            lessonPage(destination).pushedStudyToolbar()
        }
        .navigationDestination(item: $resumeDestination) { activity in
            todayActivityDestination(activity, services: legacyActivityServices)
        }
        #endif
    }

    private func lessonTitle(_ plan: DayPlan) -> some View {
        Text(plan.lesson.title).font(.largeTitle.weight(.semibold))
            .accessibilityAddTraits(.isHeader)
            .accessibilityIdentifier("today.lesson")
    }

    #if os(iOS)
    private var lessonMenu: some View {
        Menu {
            Button { lessonDestination = .nextLesson } label: {
                Label(store.t("Choose next lesson", "选择下节课"), systemImage: "calendar")
            }
            Button { lessonDestination = .studyPath } label: {
                Label(store.t("Choose study path", "选择学习路径"), systemImage: "map")
            }
            if store.todayAlternatives.count > 1 {
                Button { lessonDestination = .switchToday } label: {
                    Label(store.t("Switch today’s lesson", "切换今日课程"), systemImage: "arrow.left.arrow.right")
                }
            }
        } label: {
            Image(systemName: "ellipsis.circle")
                .font(.title2)
                .frame(minWidth: 44, minHeight: 44)
                .contentShape(Rectangle())
        }
        .menuIndicator(.hidden)
        .accessibilityLabel(store.t("More lesson actions", "更多课程操作"))
        .accessibilityHint(store.t("Choose a study path or lesson.", "选择学习路径或课程。"))
        .accessibilityIdentifier("today.lesson-more")
    }

    @ViewBuilder private func lessonPage(_ destination: LessonDestination) -> some View {
        switch destination {
        case .nextLesson: NextLessonPicker()
        case .studyPath: StudyPathPicker()
        case .switchToday: TodayPlanPicker()
        }
    }
    #endif

    private var minimumStudyColumnsWidth: CGFloat {
        #if os(iOS)
        if #available(iOS 27.1, *) { return 660 }
        #endif
        return 760
    }

    @ViewBuilder private func todayChoices() -> some View {
        let alternatives = store.todayAlternatives
        if alternatives.count > 1 {
            VStack(alignment: .leading, spacing: 12) {
                Text(store.t("Choose a plan for Today", "选择今日计划"))
                    .font(.headline).accessibilityAddTraits(.isHeader)
                Text(store.t("Each plan keeps its own progress. Choose the one to continue.",
                             "每个计划独立保留进度。请选择要继续的计划。")).font(.footnote)
                ForEach(alternatives) { other in
                    let choice = store.todayChoice(for: other)
                    let progress = store.todayChoiceProgress(other)
                    Button {
                        store.selectTodayPlan(choice)
                    } label: {
                        VStack(alignment: .leading, spacing: 4) {
                            Text(other.lesson.title)
                            Text(verbatim: progress).font(.footnote)
                                .foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                    .accessibilityLabel(Text(verbatim: other.lesson.title))
                    .accessibilityValue(Text(verbatim: progress))
                }
            }
        }
    }

    private func todayActivityLink<Label: View>(_ activity: Activity, @ViewBuilder label: @escaping () -> Label) -> some View {
        let services = legacyActivityServices
        return studyNavigationLink(.button, destination: { todayActivityDestination(activity, services: services) }, label: label)
    }

    @ViewBuilder private func todayResumeLink(_ activity: Activity, plan: DayPlan) -> some View {
        let label = StudyResumeLabel(title: resumeLabel(activity, plan))
        #if os(iOS)
        // Completing an activity changes Today's resume suggestion, not the page already open.
        Button { resumeDestination = activity } label: { label }
        #else
        todayActivityLink(activity) { label }
        #endif
    }

    private func resumeCue(_ plan: DayPlan) -> some View {
        VStack(alignment: .leading, spacing: 20) {
            Divider().overlay(Color.primary)
            if let activity = store.resume {
                Text(activity.resumeHeading(store)).font(.title.weight(.semibold))
                Text(nextDescription(activity, plan)).foregroundStyle(.secondary)
                if activity == .vocab || activity == .verbs {
                    ProgressView(value: Double(activity == .vocab ? plan.words.filter(store.isReviewed).count : plan.prompts.filter { store.verbAnswer($0) != nil }.count),
                                 total: Double(activity == .vocab ? plan.words.count : plan.prompts.count))
                        .tint(.primary)
                    Text(activity.progressLabel(in: plan, store: store)).font(.subheadline).foregroundStyle(.secondary)
                }
                todayResumeLink(activity, plan: plan)
                #if os(macOS)
                .buttonStyle(.bordered)
                .controlSize(.large)
                .tint(.primary)
                .foregroundStyle(.primary)
                #else
                .buttonStyle(.borderedProminent)
                .tint(colorScheme == .dark ? .white : .black)
                .foregroundStyle(colorScheme == .dark ? .black : .white)
                #endif
                .accessibilityIdentifier("today.resume")
            } else {
                Label(store.t("Today is complete", "今日学习已完成"), systemImage: "checkmark.circle")
                    .font(.title2.weight(.semibold))
                Text(store.t("Come back tomorrow, or revisit a word whenever you like.", "明天再来，或随时回顾想复习的单词。")).foregroundStyle(.secondary)
                studyLink(store.t("Review mistakes", "复习错误"), presentation: .inline) { MistakesView() }
            }
            #if os(iOS)
            if let assignment = store.assignment {
                TodayWordPracticeEntry(plan: plan, assignment: assignment).id(assignment)
            }
            #endif
        }
    }
    private func activityPlan(_ plan: DayPlan) -> some View {
        let done = Activity.allCases.filter(store.completed).count
        return VStack(alignment: .leading, spacing: 16) {
            Divider()
            ViewThatFits(in: .horizontal) {
                HStack {
                    Text(store.t("Today's plan", "今日计划"))
                        .font(.title2.weight(.semibold)).fixedSize()
                    Spacer()
                    Text(store.t("\(done) of 4 done", "已完成 \(done) 项，共 4 项"))
                        .font(.subheadline).foregroundStyle(.secondary).fixedSize()
                }
                VStack(alignment: .leading) {
                    Text(store.t("Today's plan", "今日计划")).font(.title2.weight(.semibold))
                    Text(store.t("\(done) of 4 done", "已完成 \(done) 项，共 4 项")).foregroundStyle(.secondary)
                }
            }
            ForEach(Array(Activity.allCases.enumerated()), id: \.element.id) { index, activity in
                let done = store.completed(activity)
                let next = store.resume == activity
                todayActivityLink(activity) {
                    HStack(alignment: .top, spacing: 12) {
                        Text(String(format: "%02d", index + 1)).font(.subheadline.monospacedDigit())
                            .foregroundStyle(next ? Color.primary : Color.secondary)
                        VStack(alignment: .leading, spacing: 6) {
                            Text(activity.planTitle(store)).fontWeight(next ? .semibold : .regular)
                            Text(done ? activity.completionLabel(in: plan, store: store) : activity.progressLabel(in: plan, store: store))
                                .font(.subheadline).foregroundStyle(.secondary)
                            if let maximum = activity.dailyGoal?.assignmentLimitNote(in: plan, store: store) {
                                Text(verbatim: maximum)
                                    .font(.footnote).foregroundStyle(.secondary)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                            if let pending = activity.dailyGoal?.nextDayMaximumLabel(in: plan, store: store) {
                                Text(verbatim: pending)
                                    .font(.footnote).foregroundStyle(.secondary)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                        }
                        Spacer()
                        Image(systemName: done ? "checkmark" : "chevron.right")
                            .font(.subheadline).foregroundStyle(.secondary)
                    }.frame(minHeight: 44).padding(.vertical, 4).contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityHint(next ? store.t("Next activity in today's plan", "今日计划的下一项") : "")
                #if os(iOS)
                if activity != Activity.allCases.last { Divider() }
                #else
                Divider()
                #endif
            }
        }
    }
    @ViewBuilder private var libraryLinks: some View {
        studyLink(presentation: .inline) { VocabularyView() } label: { Label(store.t("Vocabulary", "单词"), systemImage: "character.book.closed") }
        studyLink(presentation: .inline) { TextsView() } label: { Label(store.t("Texts", "文本"), systemImage: "text.book.closed") }
        studyLink(presentation: .inline) { ConjugationView() } label: { Label(store.t("Conjugation", "动词变位"), systemImage: "pencil.line") }
        studyLink(presentation: .inline) { GrammarView() } label: { Label(Destination.grammar.title(store), systemImage: Destination.grammar.icon) }
    }
    private func resumeLabel(_ activity: Activity, _ plan: DayPlan) -> String {
        switch activity {
        case .vocab:
            let next = store.nextWordIndex(in: plan) + 1
            return store.t("Resume word \(next)", "继续第 \(next) 个单词")
        case .verbs:
            let (number, checked) = verbResume(in: plan)
            return checked ? store.t("See feedback for form \(number)", "查看第 \(number) 个变位的反馈")
                : store.t("Resume form \(number)", "继续第 \(number) 个变位")
        case .text: return store.t("Continue lesson text", "继续课程文本")
        case .reading: return store.t("Continue daily reading", "继续每日阅读")
        }
    }
    private func nextDescription(_ activity: Activity, _ plan: DayPlan) -> String {
        switch activity {
        case .vocab:
            let next = store.nextWordIndex(in: plan) + 1
            return store.t("Pick up at word \(next) of \(plan.words.count).", "从第 \(next) 个单词继续，共 \(plan.words.count) 个。")
        case .verbs:
            let (number, checked) = verbResume(in: plan)
            return checked ? store.t("Review your answer to form \(number) of \(plan.prompts.count).",
                                     "回顾第 \(number) 个变位的答案，共 \(plan.prompts.count) 个。")
                : store.t("Pick up at form \(number) of \(plan.prompts.count).", "从第 \(number) 个变位继续，共 \(plan.prompts.count) 个。")
        case .text: return plan.lesson.text.title
        case .reading: return store.reading?.title ?? ""
        }
    }

    private func verbResume(in plan: DayPlan) -> (number: Int, checked: Bool) {
        guard let assignment = store.assignment,
              let prompt = store.verbPracticePrompt(in: assignment),
              let index = plan.prompts.firstIndex(of: prompt) else { return (store.nextVerbIndex(in: plan) + 1, false) }
        return (index + 1, store.verbAnswer(prompt) != nil)
    }
}

#if os(iOS)
private struct TodayPlanPicker: View {
    @EnvironmentObject private var store: StudyStore
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        List {
            Section {
                ForEach(store.todayAlternatives) { plan in
                    let choice = store.todayChoice(for: plan)
                    let progress = store.todayChoiceProgress(plan)
                    if store.plan?.id == plan.id {
                        planLabel(plan, progress: progress, selected: true)
                            .accessibilityElement(children: .combine)
                            .accessibilityAddTraits(.isSelected)
                    } else {
                        Button {
                            store.selectTodayPlan(choice)
                            if store.plan?.id == plan.id { dismiss() }
                        } label: {
                            planLabel(plan, progress: progress, selected: false)
                        }
                    }
                }
            } footer: {
                Text(store.t("Each plan keeps its own progress.", "每个计划独立保留进度。"))
            }
        }
        .navigationTitle(store.t("Switch today’s lesson", "切换今日课程"))
    }

    private func planLabel(_ plan: DayPlan, progress: String, selected: Bool) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            if selected {
                Label(plan.lesson.title, systemImage: "checkmark.circle")
            } else {
                Text(plan.lesson.title)
            }
            if let path = store.availablePaths.first(where: { $0.id == plan.pathID }) {
                Text(store.pathLabel(path)).font(.subheadline).foregroundStyle(Color(uiColor: .secondaryLabel))
            }
            Text(verbatim: progress).font(.footnote).foregroundStyle(Color(uiColor: .secondaryLabel))
        }
        .fixedSize(horizontal: false, vertical: true)
    }
}
#endif

@MainActor
extension Activity {
    func planTitle(_ store: StudyStore) -> String {
        switch self {
        case .vocab: store.t("Word cards", "单词卡")
        case .text: store.t("Lesson text", "课程文本")
        case .reading: store.t("Daily reading", "每日阅读")
        case .verbs: store.t("Verb practice", "动词练习")
        }
    }
    func resumeHeading(_ store: StudyStore) -> String {
        switch self {
        case .vocab: store.t("Resume word cards", "继续单词卡")
        case .text: store.t("Resume the lesson text", "继续课程文本")
        case .reading: store.t("Resume daily reading", "继续每日阅读")
        case .verbs: store.t("Resume verb practice", "继续动词练习")
        }
    }
    func progressLabel(in plan: DayPlan, store: StudyStore) -> String {
        switch self {
        case .vocab:
            let reviewed = plan.words.filter(store.isReviewed).count
            let assigned = plan.words.count
            if assigned == 1 {
                return store.t("\(reviewed) of 1 word reviewed", "共 1 个单词，已复习 \(reviewed) 个")
            }
            if assigned != plan.vocabGoal {
                return store.t("\(reviewed) of \(assigned) lesson words reviewed",
                               "本课共 \(assigned) 个单词，已复习 \(reviewed) 个")
            }
            return store.t("\(reviewed) of \(assigned) words reviewed", "已复习 \(reviewed) 个，共 \(assigned) 个单词")
        case .verbs:
            let checked = plan.prompts.filter { store.verbAnswer($0) != nil }.count
            let assigned = plan.prompts.count
            if assigned == 1 {
                return store.t("\(checked) of 1 form checked", "共 1 个变位，已检查 \(checked) 个")
            }
            if assigned != plan.verbGoal {
                return store.t("\(checked) of \(assigned) lesson forms checked",
                               "本课共 \(assigned) 个变位，已检查 \(checked) 个")
            }
            return store.t("\(checked) of \(assigned) forms checked", "已检查 \(checked) 个，共 \(assigned) 个变位")
        case .text, .reading:
            return store.completed(self) ? store.t("Read", "已读") : store.t("To read", "待读")
        }
    }
    func completionLabel(in plan: DayPlan, store: StudyStore) -> String {
        switch self {
        case .vocab where plan.words.count != plan.vocabGoal,
             .verbs where plan.prompts.count != plan.verbGoal:
            return progressLabel(in: plan, store: store)
        default:
            return store.t("Done", "已完成")
        }
    }

    var dailyGoal: DailyGoal? {
        switch self {
        case .vocab: .vocabulary
        case .verbs: .conjugation
        case .text, .reading: nil
        }
    }
}

@MainActor
extension DailyGoal {
    func assignmentLimitNote(in plan: DayPlan, store: StudyStore) -> String? {
        switch self {
        case .vocabulary:
            let count = plan.words.count, maximum = plan.vocabGoal
            if count > maximum {
                return store.t("Includes words you added. Today’s normal maximum is \(maximum).",
                               "包含你额外添加的单词。今日常规上限为 \(maximum) 个。")
            }
            guard count < maximum else { return nil }
            return store.t(count == 1
                           ? "This lesson has 1 word. Today’s maximum is \(maximum)."
                           : "This lesson has \(count) words. Today’s maximum is \(maximum).",
                           "本课有 \(count) 个单词。今日上限为 \(maximum) 个。")
        case .conjugation:
            let count = plan.prompts.count, maximum = plan.verbGoal
            guard count < maximum else { return nil }
            return store.t(count == 1
                           ? "This lesson has 1 verb form. Today’s maximum is \(maximum)."
                           : "This lesson has \(count) verb forms. Today’s maximum is \(maximum).",
                           "本课有 \(count) 个动词变位。今日上限为 \(maximum) 个。")
        }
    }

    func nextDayMaximumLabel(in plan: DayPlan, store: StudyStore) -> String? {
        guard let maximum = store.nextDayTarget(for: self, comparedTo: plan) else { return nil }
        switch self {
        case .vocabulary:
            return store.t(maximum == 1 ? "Next study day: up to 1 word." : "Next study day: up to \(maximum) words.",
                           "下个学习日：最多 \(maximum) 个单词。")
        case .conjugation:
            return store.t(maximum == 1 ? "Next study day: up to 1 verb form." : "Next study day: up to \(maximum) verb forms.",
                           "下个学习日：最多 \(maximum) 个动词变位。")
        }
    }
}
struct StudyResumeLabel: View {
    let title: String

    var body: some View {
        HStack {
            Text(title).font(.headline)
            Spacer(minLength: 16)
            Image(systemName: "arrow.right").accessibilityHidden(true)
        }
        .padding(.vertical, 8)
    }
}

struct ActivityView: View {
    let activity: Activity
    var showsWordCardHint = false
    @EnvironmentObject private var store: StudyStore
    var body: some View {
        let assignment = store.assignment
        Group {
            switch activity {
            case .vocab: DailyWordView(showsQuickStartHint: showsWordCardHint)
            case .text: ReaderView(daily: false)
            case .reading: ReaderView(daily: true)
            case .verbs: DailyVerbView()
            }
        }
        .id(assignment)
        .onAppear { if let assignment { store.touch(activity, in: assignment) } }
    }
}

private struct LearnMoreTodayButton: View {
    @EnvironmentObject private var store: StudyStore
    let assignment: StudyAssignment
    let remaining: Int

    static func title(_ store: StudyStore) -> String { store.t("Learn more today", "今天多学一点") }

    static func explanation(_ store: StudyStore, remaining: Int) -> String {
        store.t("Add the remaining \(remaining) words from this lesson. Your daily goal won’t change.",
                "添加本课剩余 \(remaining) 个单词，不更改每日目标。")
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Button { store.learnMoreToday(in: assignment) } label: {
                Label(Self.title(store), systemImage: "plus")
            }
            .buttonStyle(.bordered)
            #if os(iOS)
            .accessibilityIdentifier("today.learn-more")
            #endif
            Text(Self.explanation(store, remaining: remaining))
                .font(.footnote).foregroundStyle(.secondary)
        }
    }
}

#if os(iOS)
private extension LaterWordPractice.Entry {
    @MainActor func title(_ store: StudyStore) -> String {
        switch self {
        case .start: store.t("Start extra practice", "开始额外练习")
        case .resume: store.t("Resume extra practice", "继续额外练习")
        case .review: store.t("Review extra practice", "回顾额外练习")
        }
    }

    var symbol: String { self == .review ? "arrow.counterclockwise" : "arrow.right" }
}

private struct TodayWordPracticeEntry: View {
    @EnvironmentObject private var store: StudyStore
    @State private var added: Int?
    let plan: DayPlan
    let assignment: StudyAssignment
    private var learnTitle: String { LearnMoreTodayButton.title(store) }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            let remaining = plan.remainingWords.count
            if remaining > 0 {
                Button {
                    guard let count = store.learnMoreToday(in: assignment) else { return }
                    added = count
                    AccessibilityNotification.Announcement(confirmation(count)).post()
                } label: { actionLabel(learnTitle, icon: "plus") }
                .buttonStyle(.bordered)
                .accessibilityIdentifier("today.learn-more")
                Text(LearnMoreTodayButton.explanation(store, remaining: remaining))
                    .font(.footnote).foregroundStyle(.secondary)
            } else {
                laterPractice
            }
        }
    }

    @ViewBuilder private var laterPractice: some View {
        let practice = store.laterWordPractice(in: assignment)
        let unavailable = store.laterPracticeUnavailable
        let entry = unavailable == nil ? practice?.entry : nil
        if let entry {
            studyNavigationLink(.button, destination: { LaterWordPracticeView(assignment: assignment) }) {
                actionLabel(entry.title(store), icon: entry.symbol)
            }
            .buttonStyle(.bordered)
            .accessibilityIdentifier("today.extra-practice")
        }
        if let added {
            Text(confirmation(added)).font(.footnote)
                .accessibilityIdentifier("today.words-added")
        }
        if let message = unavailable {
            Text(message).font(.subheadline).foregroundStyle(.secondary)
        } else if entry == .start || entry == .resume {
            Text(store.t("All \(plan.words.count) lesson words are assigned. Practice words from later lessons separately.",
                         "本课 \(plan.words.count) 个单词已全部分配。可单独练习后续课程的单词。"))
                .font(.subheadline).foregroundStyle(.secondary)
        } else if entry == .review, let practice {
            Text(store.t("Extra practice complete · \(practice.reviewedCount) words reviewed",
                         "额外练习已完成 · 已复习 \(practice.reviewedCount) 个单词"))
                .font(.subheadline)
        } else {
            Text(store.t("All \(plan.words.count) lesson words are assigned. There are no new words in later lessons.",
                         "本课 \(plan.words.count) 个单词已全部分配。后续课程没有新单词可练习。"))
                .font(.subheadline).foregroundStyle(.secondary)
        }
    }

    private func actionLabel(_ title: String, icon: String) -> some View {
        // Measure the translated labels at the active text size so the button doesn't jump after saving.
        ZStack(alignment: .leading) {
            Label(learnTitle, systemImage: "plus").hidden().accessibilityHidden(true)
            Label(LaterWordPractice.Entry.start.title(store), systemImage: "arrow.right").hidden().accessibilityHidden(true)
            Label(LaterWordPractice.Entry.resume.title(store), systemImage: "arrow.right").hidden().accessibilityHidden(true)
            Label(title, systemImage: icon)
        }
        .font(.body)
        .fixedSize(horizontal: false, vertical: true)
        .frame(minWidth: 44, minHeight: 44, alignment: .leading)
        .contentShape(Rectangle())
    }

    private func confirmation(_ count: Int) -> String {
        store.t(count == 1 ? "Added 1 word to today’s lesson." : "Added \(count) words to today’s lesson.",
                "今日课程已添加 \(count) 个单词。")
    }
}

private struct LaterWordPracticeView: View {
    @EnvironmentObject private var store: StudyStore
    @Environment(\.dismiss) private var dismiss
    @State private var inspecting: String?
    @State private var showsCompletion = false
    let assignment: StudyAssignment

    var body: some View {
        Group {
            if store.isCurrent(assignment), let message = store.laterPracticeUnavailable {
                ContentUnavailableView(store.t("Extra practice unavailable", "额外练习暂不可用"),
                                       systemImage: "exclamationmark.triangle", description: Text(message))
            } else if let practice = store.laterWordPractice(in: assignment), let position = practice.position(reviewing: inspecting) {
                let card = position.card
                if showsCompletion && practice.entry == .review {
                    completion(practice)
                } else {
                    WordDetail(word: card.word, practiceLesson: card.lessonTitle)
                        .id(card.word.id)
                        .safeAreaInset(edge: .bottom, spacing: 0) {
                            controls(practice, position: position)
                        }
                }
            } else {
                ContentUnavailableView(store.t("Practice is no longer available", "额外练习已不可用"),
                                       systemImage: "rectangle.on.rectangle",
                                       description: Text(store.t("Return to Today to see what’s available.", "请返回今日学习查看可用练习。")))
            }
        }
        .onDisappear {
            inspecting = nil
            showsCompletion = false
        }
    }

    private func completion(_ practice: LaterWordPractice) -> some View {
        ContentUnavailableView {
            Label(store.t("Extra practice complete", "额外练习已完成"), systemImage: "checkmark.circle")
        } description: {
            Text(store.t("\(practice.reviewedCount) of \(practice.cards.count) words reviewed. Your lesson plan is unchanged.",
                         "共 \(practice.cards.count) 个单词，已复习 \(practice.reviewedCount) 个。今日课程计划不变。"))
                .accessibilityIdentifier("practice.completed")
        } actions: {
            VStack(spacing: 8) {
                Button {
                    guard let completed = store.laterWordPractice(in: assignment), completed.entry == .review,
                          let last = completed.cards.last else { return }
                    inspecting = last.word.id
                    showsCompletion = false
                } label: {
                    Label(store.t("Previous card", "上一张卡"), systemImage: "chevron.backward")
                        .frame(minHeight: 44)
                }
                .buttonStyle(.bordered)
                .accessibilityIdentifier("practice.previous")
                doneButton
            }
        }
        .navigationTitle(store.t("Extra practice", "额外练习"))
    }

    private var doneButton: some View {
        Button { dismiss() } label: {
            Text(store.t("Done", "完成")).frame(minHeight: 44)
        }
        .buttonStyle(.bordered)
        .accessibilityIdentifier("practice.done")
    }

    private func controls(_ practice: LaterWordPractice, position: LaterWordPractice.Position) -> some View {
        let count = practice.cards.count
        let reviewed = practice.reviewedCount
        let previous = Button {
            inspect(position.previous, from: position)
        } label: {
            Label(store.t("Previous card", "上一张卡"), systemImage: "chevron.backward")
                .frame(minHeight: 44)
                .contentShape(Rectangle())
        }
        .disabled(position.previous == nil)
        .accessibilityIdentifier("practice.previous")
        return VStack(alignment: .leading, spacing: 6) {
            Text(practice.entry == .review
                 ? store.t("Extra practice complete · \(reviewed) of \(count) reviewed", "额外练习已完成 · 已复习 \(reviewed) 个，共 \(count) 个")
                 : store.t("Extra practice · \(reviewed) of \(count) reviewed", "额外练习 · 已复习 \(reviewed) 个，共 \(count) 个"))
                .foregroundStyle(.secondary)
                .accessibilityIdentifier("practice.progress")
            Text(position.reviewed
                 ? store.t("Card \(position.number) of \(count) · Already reviewed", "第 \(position.number) 张，共 \(count) 张 · 已复习")
                 : store.t("Card \(position.number) of \(count)", "第 \(position.number) 张，共 \(count) 张"))
                .foregroundStyle(.secondary)
                .accessibilityIdentifier("practice.card-position")
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 12) {
                    previous.fixedSize(horizontal: true, vertical: false)
                    forward(practice, position: position).fixedSize(horizontal: true, vertical: false)
                }
                VStack(alignment: .leading, spacing: 6) {
                    previous
                    forward(practice, position: position)
                }
            }
            .font(.body)
        }
        .font(.footnote)
        .frame(maxWidth: StudyLibraryMeasure.maximumWidth, alignment: .leading)
        .padding(12)
        .frame(maxWidth: .infinity)
        .background(.bar)
    }

    @ViewBuilder private func forward(_ practice: LaterWordPractice, position: LaterWordPractice.Position) -> some View {
        if !position.reviewed {
            Button {
                guard store.laterWordPractice(in: assignment)?.position(reviewing: inspecting)?.card == position.card else { return }
                store.reviewLaterWord(position.card.word.id, in: assignment)
                if store.laterWordPractice(in: assignment)?.entry == .review {
                    showsCompletion = true
                }
            } label: {
                Text(practice.reviewedCount + 1 == practice.cards.count
                     ? store.t("Review and finish", "复习并完成") : store.t("Review and continue", "复习并继续"))
                    .frame(minHeight: 44)
            }
            .buttonStyle(.borderedProminent)
            .accessibilityIdentifier("practice.review")
        } else if let next = position.next {
            Button {
                inspect(next, from: position)
            } label: {
                Label(next == practice.next ? store.t("Return to current card", "返回当前卡片") : store.t("Next card", "下一张卡"),
                      systemImage: "chevron.forward")
                    .frame(minHeight: 44)
                    .contentShape(Rectangle())
            }
            .accessibilityIdentifier("practice.next")
        } else if practice.entry == .review {
            doneButton
        }
    }

    private func inspect(_ target: LaterWordPractice.Card?, from position: LaterWordPractice.Position) {
        guard let target, let practice = store.laterWordPractice(in: assignment),
              let current = practice.position(reviewing: inspecting), current.card == position.card,
              target == current.previous || target == current.next else { return }
        inspecting = target == practice.next ? nil : target.word.id
    }
}
#endif

struct SpeechButtons: View {
    enum Style {
        case prompt
        case passage
        case excerpt(listenTitle: String)
    }

    #if os(iOS)
    // Keep the playback accent for glyphs and the native bordered fill.
    private static let playbackTint = Color(uiColor: UIColor { traits in
        UIColor.systemBlue.resolvedColor(with: traits.modifyingTraits { $0.accessibilityContrast = .high })
    })
    #endif

    let text: String
    var concealsSource = false
    var showsVoiceRecovery = true
    var style: Style = .prompt
    let target: PronunciationTarget
    var narratingPassage: PronunciationTarget? = nil
    @EnvironmentObject private var store: StudyStore
    @Environment(FrenchPronunciation.self) private var speech
    @Environment(SpeechPlaybackPreparation.self) private var speechPreparation
    @State private var playbackControl = UUID()
    private var content: SpokenContent { SpokenContent(target: target, text: text) }
    private var source: PronunciationSource { speech.source(for: text) }
    private var matchesLast: Bool {
        speechPreparation.matchesLast(command(.replay), in: store, using: speech)
    }
    private var canPlay: Bool { speech.canPronounce(text) }
    private var rateFeedback: SpeechPlaybackPreparation.RateFeedback? {
        speechPreparation.rateFeedback(for: command(.replay), narrating: activePassage, in: store, using: speech)
    }
    private var activePassage: PronunciationTarget? {
        guard let narratingPassage, speech.lastTarget == narratingPassage else { return nil }
        return narratingPassage
    }
    private var canStop: Bool { rateFeedback != nil }
    private var needsVoiceRetry: Bool {
        guard !concealsSource, canPlay, matchesLast, case .failed(.voiceUnavailable) = speech.playbackState else { return false }
        return true
    }
    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            switch style {
            case .prompt, .passage:
                Text(playbackCaption).font(.caption).foregroundStyle(.secondary)
                    .accessibilityIdentifier("speech.playback-rate")
                ViewThatFits(in: .horizontal) {
                    HStack { playbackButton; audioOptions }.fixedSize(horizontal: true, vertical: false)
                    VStack(alignment: .leading, spacing: 4) { playbackButton; audioOptions }
                }
                #if os(iOS)
                .tint(Self.playbackTint)
                #endif
            case .excerpt:
                HStack(spacing: 4) {
                    playbackButton
                    if let rateFeedback {
                        Text(rateDescription(rateFeedback)).font(.caption).foregroundStyle(.secondary)
                            .accessibilityIdentifier("speech.playback-rate")
                    } else if source == .humanRecording {
                        Text(sourceName).font(.caption).foregroundStyle(.secondary)
                            .accessibilityHidden(true)
                    }
                }
                #if os(iOS)
                .tint(Self.playbackTint)
                #endif
            }
            if canPlay, matchesLast, case .failed(let failure) = speech.playbackState {
                Text(concealsSource ? store.t("Audio could not play. Try Listen again.", "无法播放音频。请再次尝试播放。") : errorMessage(failure))
                    .font(.footnote).foregroundStyle(.red)
            }
            SettingsView.VoiceRecoveryNotice(showsAvailability: showsVoiceRecovery && source == .deviceVoice,
                                             showsRetry: showsVoiceRecovery && needsVoiceRetry)
        }
        .accessibilityElement(children: .contain)
        .onChange(of: content) { previous, _ in stopOwnedPlayback(previous) }
        .onDisappear {
            if case .prompt = style {
                stopOwnedPlayback(content)
            } else {
                speechPreparation.cancel(control: playbackControl)
            }
        }
    }
    private var playbackCaption: String {
        if let rateFeedback {
            return rateDescription(rateFeedback) + (concealsSource ? "" : " · \(sourceName)")
        }
        return concealsSource ? store.t("Dictation audio", "听写音频") : sourceName
    }
    private func rateDescription(_ feedback: SpeechPlaybackPreparation.RateFeedback) -> String {
        switch feedback {
        case .preparing(let speed):
            let factor = speed.rawValue.formatted()
            return store.t("Preparing at \(factor)×", "正在准备 · \(factor) 倍速")
        case .playing(let speed):
            let factor = speed.rawValue.formatted()
            return store.t("Playing at \(factor)×", "正在播放 · \(factor) 倍速")
        }
    }
    private var sourceName: String {
        source == .humanRecording ? store.t("Human recording", "真人录音") : store.t("Device voice", "设备语音")
    }
    private var playbackTitle: String {
        if canStop { return store.t("Stop audio", "停止播放") }
        switch style {
        case .prompt: return store.t("Listen", "听发音")
        case .passage: return store.t("Listen to passage", "听全文")
        case .excerpt(let listenTitle): return listenTitle
        }
    }
    private var playbackIcon: String { canStop ? "stop.fill" : "speaker.wave.2" }
    @ViewBuilder private var titledPlaybackLabel: some View {
        #if os(iOS)
        Label {
            let title = Text(playbackTitle)
            if canPlay || canStop {
                // The native tinted fill does not give the blue title enough contrast.
                title.foregroundStyle(Color(uiColor: .label))
            } else {
                title
            }
        } icon: {
            Image(systemName: playbackIcon)
        }
        #else
        Label(playbackTitle, systemImage: playbackIcon)
        #endif
    }
    private func errorMessage(_ error: PronunciationError) -> String {
        switch error {
        case .automaticFranceVoiceUnavailable:
            store.t("Automatic has no eligible French (France) voice. Open French Voice Settings to install a voice or choose one manually.",
                    "没有可供自动模式使用的法语（法国）语音。请打开法语语音设置，安装或手动选择语音。")
        case .automaticVoicePolicyUnavailable:
            store.t("Automatic voice setup is unavailable. Choose an installed French voice manually or update Atelier.",
                    "自动语音设置不可用。请手动选择已安装的法语语音，或更新 Atelier。")
        case .recordingUnavailable:
            store.t("This recording could not play. Try Listen again.", "此录音无法播放。请再次尝试播放。")
        case .voiceUnavailable:
            store.t("The device couldn’t open this voice. Try another French voice or refresh the list.", "设备无法加载此语音。请选择其他法语语音或刷新列表。")
        case .interrupted:
            store.t("Playback was interrupted. Try Listen again.", "播放已中断。请再次尝试播放。")
        default:
            store.t("Audio could not play. Try Listen again.", "无法播放音频。请再次尝试播放。")
        }
    }
    @ViewBuilder private var playbackButton: some View {
        let listen = command(.listen)
        switch style {
        case .prompt, .passage:
            Button { togglePlayback(listen) } label: {
                titledPlaybackLabel
                    .labelStyle(.titleAndIcon)
                    .fixedSize(horizontal: false, vertical: true)
                    .audioTouchTarget()
            }
            .buttonStyle(.bordered)
            .disabled(!canPlay && !canStop)
        case .excerpt:
            Button { togglePlayback(listen) } label: {
                Image(systemName: playbackIcon)
                    .foregroundStyle(.tint)
                    .audioTouchTarget()
                    .contentShape(Rectangle())
            }
            .buttonStyle(.borderless)
            .accessibilityLabel(playbackTitle)
            .accessibilityHint(canStop ? "" : sourceName)
            .help(canStop ? playbackTitle : "\(playbackTitle) · \(sourceName)")
            .disabled(!canPlay && !canStop)
        }
    }
    private var audioOptions: some View {
        let slower = store.requestedSpeed.nextSlower
        let listen = command(.listen)
        let replay = command(.replay)
        return Menu {
            Button {
                if let slower { play(listen, speed: .oneShot(slower)) }
            } label: {
                Label(slowerTitle(slower), systemImage: "tortoise")
            }
            .disabled(slower == nil)
            .accessibilityHint(slower == nil ? "" : store.t("Doesn't change your speed setting.", "不更改速度设置。"))
            Button {
                play(replay, speed: .requested(store.requestedSpeed))
            } label: {
                Label(store.t("Replay", "重播"), systemImage: "arrow.counterclockwise")
            }
            .disabled(!matchesLast)
        } label: {
            Image(systemName: "ellipsis.circle")
                .audioTouchTarget()
                .contentShape(Rectangle())
        }
        .menuIndicator(.hidden)
        .accessibilityLabel(store.t("Audio options", "播放选项"))
        .help(store.t("Audio options", "播放选项"))
        .disabled(!canPlay)
    }
    private func slowerTitle(_ speed: PronunciationSpeed?) -> String {
        guard let speed else { return store.t("Already at the slowest speed.", "已是最慢速度。") }
        let factor = speed.rawValue.formatted()
        return store.t("Slower this time · \(factor)×", "仅本次放慢 · \(factor) 倍速")
    }
    private func togglePlayback(_ command: SpeechPlaybackPreparation.Command) {
        guard command.profile == store.generation else { return }
        if canStop {
            if activePassage != nil {
                speechPreparation.cancel(control: playbackControl)
                speech.stop()
            } else {
                stopOwnedPlayback(content)
            }
        } else {
            play(command, speed: .requested(store.requestedSpeed))
        }
    }
    private func stopOwnedPlayback(_ owner: SpokenContent) {
        speechPreparation.cancel(control: playbackControl)
        if speech.hasActivePlayback, speech.lastTarget == owner.target,
           speech.lastText?.utf8.elementsEqual(owner.text.utf8) == true { speech.stop() }
    }

    private func command(_ action: SpeechPlaybackPreparation.Command.Action) -> SpeechPlaybackPreparation.Command {
        .init(action: action, text: text, target: target, control: playbackControl, profile: store.generation)
    }
    private func play(_ command: SpeechPlaybackPreparation.Command, speed: PronunciationSpeedChoice) {
        #if os(iOS)
        speechPreparation.play(command, speed: speed, in: store, using: speech, afterActivationIf: {
            UIApplication.shared.applicationState == .active
        })
        #else
        speechPreparation.play(command, speed: speed, in: store, using: speech)
        #endif
    }
}
extension FrenchPronunciation {
    var hasActivePlayback: Bool { playbackState == .preparing || playbackState == .speaking }
    var speechHighlight: SpeechHighlight? {
        SpeechHighlight(state: playbackState, target: lastTarget, text: lastText,
                        range: playbackSource == .deviceVoice ? spokenRange : nil)
    }
}

struct SpokenText: View {
    let text: String
    let target: PronunciationTarget
    @Environment(FrenchPronunciation.self) private var speech

    var body: some View {
        let rendered = AttributedString(text)
        let range = speech.speechHighlight?.range(for: SpokenContent(target: target, text: text))
        Text(range.map { rendered.highlightingSpeech($0) } ?? rendered)
    }
}

struct SpokenPhrase: View {
    let text: String
    var translation: String? = nil
    var showsVoiceRecovery = true
    @State private var scope = UUID()

    var body: some View {
        let target = PronunciationTarget(scope: scope)
        VStack(alignment: .leading, spacing: 8) {
            SpokenText(text: text, target: target).font(.title3)
            if let translation { Text(verbatim: translation).foregroundStyle(.secondary) }
            SpeechButtons(text: text, showsVoiceRecovery: showsVoiceRecovery, target: target)
        }
    }
}

private extension View {
    @ViewBuilder func audioTouchTarget() -> some View {
        #if os(iOS)
        frame(minWidth: 44, minHeight: 44)
        #else
        self
        #endif
    }
}

struct SpeechSpeedPicker: View {
    @EnvironmentObject private var store: StudyStore
    @Environment(FrenchPronunciation.self) private var speech
    @Environment(SpeechPlaybackPreparation.self) private var speechPreparation
    var showsCurrentWhenLocked = false

    private var current: PronunciationSpeed? {
        showsCurrentWhenLocked ? speechPreparation.lockedDeviceRate(using: speech) : nil
    }

    private var timingHint: String {
        if !speech.canChangePlaybackSpeed {
            return store.t("Stop Device Voice or wait for it to finish to change speed.",
                           "停止设备语音或等待播放结束后，即可更改速度。")
        }
        if speech.playbackSource == .humanRecording, speech.playbackState == .speaking {
            return store.t("Changes the speed of the current recording.", "立即更改当前录音的播放速度。")
        }
        if speechPreparation.pendingUsesRequestedSpeed {
            return store.t("Changes the speed of the audio that’s preparing.", "更改正在准备的音频的播放速度。")
        }
        if speech.playbackState == .preparing {
            return store.t("Applies to Listen or Replay if it hasn’t been handed off for playback; otherwise applies next.",
                           "如果朗读或重播尚未交给播放系统，新速度会在本次生效；否则应用于下一次。")
        }
        return store.t("Applies to the next Listen or Replay.", "应用于下一次朗读或重播。")
    }

    var body: some View {
        let shown = current ?? store.requestedSpeed
        let factor = "\(shown.rawValue.formatted())×"
        Picker(selection: Binding(get: { shown }, set: { speed in
            speechPreparation.selectRequestedSpeed(speed, in: store, speech: speech)
        })) {
            ForEach(PronunciationSpeed.allCases, id: \.self) { speed in
                Text("\(speed.rawValue.formatted())×").tag(speed)
            }
        } label: {
            Label(factor, systemImage: "speedometer")
        }
        .pickerStyle(.menu)
        .disabled(!speech.canChangePlaybackSpeed)
        .accessibilityLabel(current == nil ? store.t("Saved playback speed", "已保存的朗读速度") :
                            store.t("Current playback speed", "当前朗读速度"))
        .accessibilityValue(factor)
        .accessibilityHint(timingHint)
        .help(timingHint)
    }
}
extension View {
    @ViewBuilder func desktopSheetMinimum(width: CGFloat, height: CGFloat) -> some View {
        #if os(macOS)
        frame(minWidth: width, minHeight: height)
        #else
        self
        #endif
    }

    @MainActor func pronunciationToolbar() -> some View {
        toolbar { ToolbarItem { SpeechSpeedPicker(showsCurrentWhenLocked: true) } }
            .modifier(StopPronunciationOnExit())
    }
}
private struct StopPronunciationOnExit: ViewModifier {
    @Environment(FrenchPronunciation.self) private var speech
    @Environment(SpeechPlaybackPreparation.self) private var speechPreparation
    func body(content: Content) -> some View {
        content.onDisappear { speechPreparation.stop(speech) }
    }
}
struct WordDetail: View {
    let word: Word
    var dismissWordCardHint: (() -> Void)?
    var practiceLesson: String?
    #if os(iOS)
    var onDailyScroll: ((DailyCardScrollGeometry) -> Void)?
    #endif
    @EnvironmentObject private var store: StudyStore
    @Environment(FrenchPronunciation.self) private var speech
    @Environment(SpeechPlaybackPreparation.self) private var speechPreparation
    @State private var playbackScope = UUID()
    var body: some View {
        Group {
            #if os(iOS)
            if let onDailyScroll {
                scrollableDailyCard(onScroll: onDailyScroll)
            } else {
                detailList
            }
            #else
            detailList
            #endif
        }
        .navigationTitle(word.fr)
        .pronunciationToolbar()
        .onChange(of: word) { _, _ in
            speechPreparation.cancel(scope: playbackScope)
            if speech.lastTarget?.scope == playbackScope && speech.hasActivePlayback { speech.stop() }
            playbackScope = UUID()
        }
    }

    private var detailList: some View {
        let wordTarget = PronunciationTarget(scope: playbackScope, excerpt: 0)
        let exampleTarget = PronunciationTarget(scope: playbackScope, excerpt: 1)
        return List {
            if let practiceLesson {
                Section {
                    Text(practiceLesson)
                    Text(store.t("Saved on this device. Doesn’t count toward Today or complete a later lesson.",
                                 "仅保存在此设备。不计入今日进度，也不会完成后续课程。"))
                        .font(.footnote).foregroundStyle(.secondary)
                } header: {
                    Text(store.t("Extra practice", "额外练习"))
                }
            }
            Section {
                #if os(macOS)
                VStack(alignment: .leading, spacing: 10) {
                    wordHeading(target: wordTarget)
                    VStack(alignment: .leading, spacing: 4) {
                        wordMeaning
                        wordGrammar
                    }
                }
                .fixedSize(horizontal: false, vertical: true)
                .padding(.vertical, 8)
                #else
                wordHeading(target: wordTarget)
                wordMeaning
                wordGrammar
                #endif
                reviewHint()
                SpeechButtons(text: word.prompt, target: wordTarget)
                if practiceLesson == nil { saveWordButton }
            }
            #if os(macOS)
            .controlSize(.large)
            #endif
            Section(store.t("Example", "例句")) {
                #if os(macOS)
                VStack(alignment: .leading, spacing: 6) {
                    exampleText(target: exampleTarget)
                    exampleTranslation
                }
                .fixedSize(horizontal: false, vertical: true)
                .padding(.vertical, 8)
                #else
                exampleText(target: exampleTarget)
                exampleTranslation
                #endif
                SpeechButtons(text: word.example.plain, target: exampleTarget)
            }
            #if os(macOS)
            .controlSize(.large)
            #endif
        }
        #if os(macOS)
        .studyLibraryMeasure()
        #endif
    }

    #if os(iOS)
    private func scrollableDailyCard(onScroll: @escaping (DailyCardScrollGeometry) -> Void) -> some View {
        let wordTarget = PronunciationTarget(scope: playbackScope, excerpt: 0)
        let exampleTarget = PronunciationTarget(scope: playbackScope, excerpt: 1)
        return ScrollViewReader { scroll in
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    VStack(alignment: .leading, spacing: 8) {
                        wordHeading(target: wordTarget)
                        wordMeaning
                        wordGrammar
                        reviewHint(dailyMobile: true)
                        SpeechButtons(text: word.prompt, target: wordTarget)
                        saveWordButton.buttonStyle(.borderless)
                    }
                    Divider()
                    VStack(alignment: .leading, spacing: 8) {
                        Text(store.t("Example", "例句")).font(.headline).accessibilityAddTraits(.isHeader)
                        exampleText(target: exampleTarget)
                        exampleTranslation
                        SpeechButtons(text: word.example.plain, target: exampleTarget)
                    }
                }
                .padding(16)
                .frame(maxWidth: StudyLibraryMeasure.maximumWidth, alignment: .leading)
                .frame(maxWidth: .infinity)
                .id("daily-word-content")
                .onGeometryChange(for: DailyCardScrollGeometry.self, of: { proxy in
                    let space: NamedCoordinateSpace = .scrollView(axis: .vertical)
                    return DailyCardScrollGeometry(
                        contentHeight: proxy.size.height,
                        viewportHeight: proxy.bounds(of: space)?.height ?? 0,
                        offset: -proxy.frame(in: space).minY
                    )
                }, action: onScroll)
            }
            .onChange(of: word.id) { _, _ in scroll.scrollTo("daily-word-content", anchor: .top) }
        }
    }
    #endif

    private var wordMeaning: some View { Text(word.meaning.text(store.language)).font(.title3) }
    private var wordGrammar: some View {
        Text([word.pos, word.gender].compactMap { $0 }.joined(separator: " · ")).foregroundStyle(.secondary)
    }
    private func exampleText(target: PronunciationTarget) -> some View {
        SpokenText(text: word.example.plain, target: target).font(.title3).textSelection(.enabled)
    }
    private var exampleTranslation: some View { Text(word.example.translation(store.language)).foregroundStyle(.secondary) }

    @ViewBuilder private func reviewHint(dailyMobile: Bool = false) -> some View {
        if let dismissWordCardHint {
            VStack(alignment: .leading, spacing: 6) {
                Text(dailyMobile
                     ? store.t("Listen when audio is available. Reviewing counts this word toward Today.", "有音频时可听发音。复习后，这个单词会计入今日进度。")
                     : store.t("Use Listen to hear the word when audio is available. Reviewed · Next counts it toward Today and moves on.",
                               "有音频时，选择「听发音」听单词。选择「已复习 · 下一个」会计入今日进度，并移到下一张卡。"))
                    .font(.footnote)
                    .fixedSize(horizontal: false, vertical: true)
                Button(store.t("Got it", "知道了"), action: dismissWordCardHint)
                    .buttonStyle(.bordered)
            }
        }
    }

    private var saveWordButton: some View {
        Button { store.save(word) } label: {
            Label(store.isSaved(word) ? store.t("Unsave", "取消收藏") : store.t("Save word", "收藏单词"),
                  systemImage: store.isSaved(word) ? "bookmark.fill" : "bookmark")
        }
    }

    private func wordHeading(target: PronunciationTarget) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            SpokenText(text: word.prompt, target: target).font(.largeTitle.weight(.semibold))
            if let ipa = store.curriculum?.ipa(for: word) {
                Text(verbatim: ipa)
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityLabel(Text(verbatim: store.t("Pronunciation (IPA): \(ipa)", "发音（国际音标）：\(ipa)")))
            }
        }
        .textSelection(.enabled)
    }
}

#if os(iOS)
struct DailyCardScrollGeometry: Equatable, Sendable {
    let contentHeight: CGFloat
    let viewportHeight: CGFloat
    let offset: CGFloat

    var scrollRange: CGFloat { max(0, contentHeight - viewportHeight) }
    var boundedOffset: CGFloat { min(max(0, offset), scrollRange) }
}

private final class DailyCardScrollDirection {
    private var previous: DailyCardScrollGeometry?
    private var turningPoint: CGFloat = 0

    func reset() { turningPoint = previous?.boundedOffset ?? 0 }

    func update(_ geometry: DailyCardScrollGeometry, collapsed: Bool) -> Bool {
        let last = previous
        previous = geometry
        let offset = geometry.boundedOffset
        guard geometry.viewportHeight > 0, offset > 0 else {
            turningPoint = offset
            return false
        }
        // A footer resize can clamp the offset at the bottom without a user scroll.
        guard let last, last.viewportHeight == geometry.viewportHeight, last.contentHeight == geometry.contentHeight else {
            turningPoint = offset
            return collapsed
        }
        if collapsed {
            turningPoint = max(turningPoint, offset)
            guard turningPoint - offset >= 16 else { return true }
        } else {
            turningPoint = min(turningPoint, offset)
            guard geometry.scrollRange >= 44, offset - turningPoint >= 24 else { return false }
        }
        turningPoint = offset
        return !collapsed
    }
}
#endif

struct DailyWordView: View {
    @EnvironmentObject private var store: StudyStore
    var showsQuickStartHint = false
    @State private var index: Int?
    @State private var dismissedQuickStartHint = false
    #if os(iOS)
    @Environment(\.accessibilityVoiceOverEnabled) private var voiceOver
    @Environment(\.dynamicTypeSize) private var typeSize
    @State private var controlsCollapsed = false
    @State private var scrollDirection = DailyCardScrollDirection()
    private var autoCollapses: Bool { !voiceOver && !typeSize.isAccessibilitySize }
    #endif

    var body: some View {
        if let plan = store.plan, let assignment = store.assignment, !plan.words.isEmpty {
            let current = min(index ?? store.nextWordIndex(in: plan), plan.words.count - 1)
            let word = plan.words[current]
            let dismissHint: (() -> Void)? = showsQuickStartHint && !dismissedQuickStartHint
                ? { dismissedQuickStartHint = true } : nil
            VStack(spacing: 0) {
                #if os(macOS)
                WordDetail(word: word, dismissWordCardHint: dismissHint)
                VStack(spacing: 0) {
                    cardFooter(plan: plan, assignment: assignment, current: current)
                }
                .controlSize(.large)
                .frame(maxWidth: StudyLibraryMeasure.maximumWidth)
                .frame(maxWidth: .infinity)
                #else
                if ProcessInfo.processInfo.isiOSAppOnMac {
                    WordDetail(word: word, dismissWordCardHint: dismissHint)
                    cardFooter(plan: plan, assignment: assignment, current: current)
                } else {
                    WordDetail(word: word, dismissWordCardHint: dismissHint, onDailyScroll: updateScroll)
                    mobileFooter(plan: plan, assignment: assignment, current: current)
                }
                #endif
            }
            .id(plan.id)
            #if os(iOS)
            .onChange(of: plan.id) { _, _ in index = nil }
            #endif
        } else { NoDayView() }
    }

    #if os(iOS)
    private func updateScroll(_ geometry: DailyCardScrollGeometry) {
        let collapsed = scrollDirection.update(geometry, collapsed: controlsCollapsed && autoCollapses)
        let showCompact = autoCollapses && collapsed
        if controlsCollapsed != showCompact { controlsCollapsed = showCompact }
    }

    private func revealControls() {
        scrollDirection.reset()
        controlsCollapsed = false
    }

    private func mobileFooter(plan: DayPlan, assignment: StudyAssignment, current: Int) -> some View {
        let position = store.t("Card \(current + 1) of \(plan.words.count)", "第 \(current + 1) 张，共 \(plan.words.count) 张")
        let complete = store.completed(.vocab)
        let last = current == plan.words.count - 1
        let remaining = plan.remainingWords.count
        return Group {
            if controlsCollapsed && autoCollapses {
                Button(action: revealControls) {
                    Label("\(current + 1) / \(plan.words.count)", systemImage: "chevron.up")
                        .font(.footnote.weight(.medium))
                        .monospacedDigit()
                        .frame(maxWidth: .infinity, minHeight: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(store.t("Show card controls", "显示单词卡控件"))
                .accessibilityValue(position)
            } else {
                let previous = Button {
                    revealControls()
                    index = max(0, current - 1)
                } label: {
                    Label(store.t("Previous card", "上一张卡"), systemImage: "chevron.backward")
                        .labelStyle(.iconOnly)
                        .frame(minWidth: 44, minHeight: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(current == 0)
                let progress = Group {
                    if complete {
                        Label(store.t("Complete", "已完成"), systemImage: "checkmark.circle")
                            .accessibilityLabel(store.t("Vocabulary complete", "单词学习已完成"))
                            .accessibilityValue(position)
                    } else {
                        Text("\(current + 1) / \(plan.words.count)")
                            .monospacedDigit()
                            .accessibilityLabel(position)
                    }
                }
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .fixedSize()
                let more = Menu {
                    Section {
                        Button(remaining == 1 ? store.t("Add 1 word", "添加 1 个单词") : store.t("Add \(remaining) words", "添加 \(remaining) 个单词"),
                               systemImage: "plus") {
                            store.learnMoreToday(in: assignment)
                        }
                    } header: {
                        Text(store.t("Your daily goal won’t change.", "不会更改每日目标。"))
                    }
                } label: {
                    Label(store.t("More word card options", "更多单词卡选项"), systemImage: "ellipsis.circle")
                        .labelStyle(.iconOnly)
                        .frame(minWidth: 44, minHeight: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityHint(store.t("Adds words without changing your daily goal.", "添加单词不会更改每日目标。"))
                let extraPracticeEntry = remaining == 0 ? store.laterWordPractice(in: assignment)?.entry : nil
                let review = Button {
                    if reviewAndAdvance(plan: plan, assignment: assignment, current: current) { revealControls() }
                } label: {
                    HStack(spacing: 6) {
                        Text(store.t("Review", "复习"))
                        if !last {
                            Image(systemName: "chevron.forward")
                                .font(.footnote.weight(.semibold))
                                .accessibilityHidden(true)
                        }
                    }
                    .font(.subheadline.weight(.semibold))
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 4)
                    .frame(minWidth: 44, minHeight: 44)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.borderless)
                .accessibilityLabel(last ? store.t("Review this card", "复习此卡")
                                         : store.t("Review and go to the next card", "复习并继续到下一张卡"))
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 8) {
                        previous
                        progress
                        Spacer(minLength: 4)
                        if !complete || !last { review.fixedSize(horizontal: true, vertical: false) }
                        if remaining > 0 { more } else if let extraPracticeEntry { extraPracticeLink(assignment, entry: extraPracticeEntry) }
                    }
                    VStack(spacing: 4) {
                        HStack {
                            previous
                            Spacer()
                            progress
                            Spacer()
                            if remaining > 0 { more } else if let extraPracticeEntry { extraPracticeLink(assignment, entry: extraPracticeEntry) }
                        }
                        if !complete || !last { review }
                    }
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 6)
            }
        }
        .frame(maxWidth: StudyLibraryMeasure.maximumWidth)
        .frame(maxWidth: .infinity)
        .background(.bar)
        .overlay(alignment: .top) { Divider().allowsHitTesting(false) }
        .onChange(of: autoCollapses) { _, _ in revealControls() }
    }

    private func extraPracticeLink(_ assignment: StudyAssignment, entry: LaterWordPractice.Entry) -> some View {
        studyNavigationLink(.button, destination: { LaterWordPracticeView(assignment: assignment) }) {
            Label(entry.title(store), systemImage: "plus.circle")
                .labelStyle(.iconOnly)
                .frame(minWidth: 44, minHeight: 44)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityHint(store.t("Opens extra practice without changing today's plan.", "打开额外练习，不更改今日计划。"))
        .accessibilityIdentifier("word-cards.later-practice")
    }
    #endif

    @discardableResult
    private func reviewAndAdvance(plan: DayPlan, assignment: StudyAssignment, current: Int) -> Bool {
        guard store.review(plan.words[current], in: assignment) else { return false }
        dismissedQuickStartHint = true
        index = min(current + 1, plan.words.count - 1)
        return true
    }

    @ViewBuilder private func cardFooter(plan: DayPlan, assignment: StudyAssignment, current: Int) -> some View {
        let previous = Button(store.t("Previous", "上一个")) { index = max(0, current - 1) }.disabled(current == 0)
        let count = Text("\(current + 1) / \(plan.words.count)").monospacedDigit()
        let next = Button(store.t("Reviewed · Next", "已复习 · 下一个")) {
            _ = reviewAndAdvance(plan: plan, assignment: assignment, current: current)
        }.buttonStyle(.borderedProminent)
        #if os(macOS)
        macStudyActionRow { previous; count; next }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding()
        #else
        HStack { previous; Spacer(); count; Spacer(); next }.padding()
        #endif
        if store.completed(.vocab) {
            Text(store.t("Vocabulary complete", "单词学习已完成")).padding(.bottom)
        }
        if !plan.remainingWords.isEmpty {
            LearnMoreTodayButton(assignment: assignment, remaining: plan.remainingWords.count)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding([.horizontal, .bottom])
        }
    }
}
struct NoDayView: View {
    @EnvironmentObject private var store: StudyStore
    var body: some View {
        ContentUnavailableView(store.t("No lesson assigned", "暂无课程"), systemImage: "book",
                               description: Text(store.t("Choose a learning path in Lessons.", "请在课程中选择学习路径。")))
    }
}
