import SwiftUI

@main
struct MacRightApp: App {
    var body: some Scene {
        Window("MacRight+", id: "main") {
            ContentView()
        }
        .windowResizability(.contentMinSize)
        .defaultSize(width: 1140, height: 730)
        .windowToolbarStyle(.unifiedCompact)
        .commands { SettingsShortcut() }
    }
}

private struct SettingsShortcut: Commands {
    @Environment(\.openWindow) private var openWindow

    var body: some Commands {
        CommandGroup(replacing: .appSettings) {
            Button("设置…") { openWindow(id: "main") }
                .keyboardShortcut(",")
        }
    }
}
