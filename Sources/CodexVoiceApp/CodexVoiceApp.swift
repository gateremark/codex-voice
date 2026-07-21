import SwiftUI

@main
struct CodexVoiceApplication: App {
    @StateObject private var model = AppModel()

    var body: some Scene {
        WindowGroup("Codex Voice") {
            ContentView(model: model)
                .frame(minWidth: 980, minHeight: 680)
        }
        .defaultSize(width: 1180, height: 780)
        .windowStyle(.hiddenTitleBar)
        .commands {
            CommandGroup(after: .appInfo) {
                Button("Connect to Codex") {
                    model.connect()
                }
                .keyboardShortcut("k", modifiers: [.command, .shift])

                Button("Stop Active Task") {
                    model.stopActiveTask()
                }
                .keyboardShortcut(".", modifiers: [.command])
                .disabled(model.activeTurnID == nil)
            }
        }
    }
}

