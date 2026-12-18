#if targetEnvironment(macCatalyst)
import SwiftUI
import UIKit

/// Configures the hosting window scene the moment the view lands in a window: unified titlebar toolbar,
/// visible window title, and a minimum window size.
private final class MacWindowConfiguratorView: UIView {
    var minimumSize = CGSize(width: 900, height: 600)
    var showsTitle = true
    var onFullScreenChange: ((Bool) -> Void)?
    private var lastFullScreen = false

    override func layoutSubviews() {
        super.layoutSubviews()
        guard onFullScreenChange != nil, let window, let screen = window.windowScene?.screen else { return }
        // In system full screen the window fills the display; a zoomed window still leaves the menu bar
        // and title bar out of its height.
        let full = window.bounds.width >= screen.bounds.width - 2 && window.bounds.height >= screen.bounds.height - 2
        guard full != lastFullScreen else { return }
        lastFullScreen = full
        onFullScreenChange?(full)
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        guard let scene = window?.windowScene else { return }
        scene.titlebar?.toolbarStyle = .unified
        scene.titlebar?.titleVisibility = showsTitle ? .visible : .hidden
        scene.sizeRestrictions?.minimumSize = minimumSize
    }
}

private struct MacWindowConfigurator: UIViewRepresentable {
    let minimumSize: CGSize
    var showsTitle = true
    var onFullScreenChange: ((Bool) -> Void)?

    func makeUIView(context: Context) -> UIView {
        let view = MacWindowConfiguratorView()
        view.minimumSize = minimumSize
        view.showsTitle = showsTitle
        view.onFullScreenChange = onFullScreenChange
        view.isUserInteractionEnabled = false
        return view
    }

    func updateUIView(_ uiView: UIView, context: Context) {
        (uiView as? MacWindowConfiguratorView)?.onFullScreenChange = onFullScreenChange
    }
}

private struct MacWindowChromeModifier: ViewModifier {
    let minimumSize: CGSize
    let tracksFullScreen: Bool
    let showsTitle: Bool
    @State private var isFullScreen = false

    func body(content: Content) -> some View {
        content
            .environment(\.macWindowIsFullScreen, tracksFullScreen && isFullScreen)
            .background(
                MacWindowConfigurator(
                    minimumSize: minimumSize,
                    showsTitle: showsTitle,
                    onFullScreenChange: tracksFullScreen ? { full in isFullScreen = full } : nil
                )
            )
    }
}

extension View {
    /// Mac Catalyst window chrome (unified toolbar, title, minimum size). Apply once per window root.
    /// `tracksFullScreen` (main window only) publishes system full screen as `\.macWindowIsFullScreen`.
    func macWindowChrome(minimumSize: CGSize = CGSize(width: 900, height: 600), tracksFullScreen: Bool = false, showsTitle: Bool = true) -> some View {
        modifier(MacWindowChromeModifier(minimumSize: minimumSize, tracksFullScreen: tracksFullScreen, showsTitle: showsTitle))
    }
}

/// Keeps the Settings window single-instance. `WindowGroup` has no "reuse the open window" option on
/// Catalyst (and `Settings`/`Window` scenes are unavailable there), so the window reports its scene session
/// and later opens bring that scene forward instead of creating another.
@MainActor
enum MacSettingsWindow {
    private static var sessionID: String?

    fileprivate static func register(_ scene: UIWindowScene) {
        sessionID = scene.session.persistentIdentifier
    }

    static func open(using openWindow: OpenWindowAction) {
        if let sessionID,
           let scene = UIApplication.shared.connectedScenes.first(where: { $0.session.persistentIdentifier == sessionID }) {
            UIApplication.shared.requestSceneSessionActivation(scene.session, userActivity: nil, options: nil, errorHandler: nil)
        } else {
            openWindow(id: "settings")
        }
    }
}

private final class SceneReporterView: UIView {
    var onScene: ((UIWindowScene) -> Void)?

    override func didMoveToWindow() {
        super.didMoveToWindow()
        if let scene = window?.windowScene { onScene?(scene) }
    }
}

private struct SceneReporter: UIViewRepresentable {
    let onScene: (UIWindowScene) -> Void

    func makeUIView(context: Context) -> UIView {
        let view = SceneReporterView()
        view.onScene = onScene
        view.isUserInteractionEnabled = false
        return view
    }

    func updateUIView(_ uiView: UIView, context: Context) {}
}

/// Root of the "Settings…" window (⌘,).
struct MacSettingsWindowView: View {
    var engineManager: SpeechEngineManager
    var playback: PlaybackController
    var libraryStore: LibraryStore
    var syncService: SyncService

    var body: some View {
        NavigationStack {
            SettingsView(
                engineManager: engineManager,
                playback: playback,
                libraryStore: libraryStore,
                syncService: syncService
            )
        }
        .frame(minWidth: 520, minHeight: 480)
        .macWindowChrome(minimumSize: CGSize(width: 520, height: 480))
        .background(SceneReporter { MacSettingsWindow.register($0) })
    }
}
#endif
