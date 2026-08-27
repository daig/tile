import AppKit
import SwiftUI

final class AppDelegate: NSObject, NSApplicationDelegate {
    private var globalHotKey: GlobalHotKey?

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApplication.shared.setActivationPolicy(.accessory)
        globalHotKey = GlobalHotKey()
    }
}

@main
struct TileApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate

    var body: some Scene {
        MenuBarExtra("Tile", systemImage: "square.grid.2x2") {
            ContentView()
        }
    }
}
