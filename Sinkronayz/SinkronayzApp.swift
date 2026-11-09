import AppKit
import SwiftUI

@main
struct SinkronayzApp: App {
    @NSApplicationDelegateAdaptor(SinkronayzAppDelegate.self) private var appDelegate

    var body: some Scene {
        Window("Sinkronayz", id: "main") {
            if #available(macOS 15.0, *) {
                ContentView(engine: appDelegate.engine)
                    .windowFullScreenBehavior(.disabled)
            } else {
                ContentView(engine: appDelegate.engine)
            }
        }
        .defaultSize(width: 660, height: 810)
        .windowResizability(.contentSize)
    }
}

@MainActor
final class SinkronayzAppDelegate: NSObject, NSApplicationDelegate {
    let engine = AudioEngine()

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }

    func applicationWillTerminate(_ notification: Notification) { engine.shutdown() }
}
