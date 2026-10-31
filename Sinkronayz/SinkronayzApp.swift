import AppKit
import SwiftUI

@main
struct SinkronayzApp: App {
    @NSApplicationDelegateAdaptor(SinkronayzAppDelegate.self) private var appDelegate

    var body: some Scene {
        Window("Sinkronayz", id: "main") {
            ContentView(engine: appDelegate.engine)
        }
        .defaultSize(width: 540, height: 670)
        .windowResizability(.contentMinSize)
    }
}

@MainActor
final class SinkronayzAppDelegate: NSObject, NSApplicationDelegate {
    let engine = AudioEngine()

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }

    func applicationWillTerminate(_ notification: Notification) { engine.shutdown() }
}
