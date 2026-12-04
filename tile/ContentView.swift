import AppKit
import SwiftUI

struct ContentView: View {
    @State private var hotKeyPreferences = HotKeyPreferences.shared
    @State private var windowTiler = WindowTiler.shared

    var body: some View {
        Button("Start Visual Mode") {
            VisualModeController.shared.start()
        }

        Button(visualModeShortcutLabel) {
            hotKeyPreferences.startRecording(.visualMode)
        }
        Button("Tile Focused Window") {
            VisualModeController.shared.startWithFocusedWindow()
        }
        Button(focusedVisualModeShortcutLabel) {
            hotKeyPreferences.startRecording(.focusedVisualMode)
        }
        Text("Rows: A S D F · Columns: J K L ;")

        Divider()

        Button("Tile Left Half") {
            WindowTiler.shared.tileFocusedWindowToLeftHalf()
        }

        Text("Global shortcut: ⌃⌥←")
        Text("Grid: 4 × 4")

        Divider()

        if windowTiler.accessibilityGranted {
            Text("Accessibility Permission: Granted")
        } else {
            Button("Grant Accessibility Permission") {
                windowTiler.requestAccessibilityPermission()
            }
        }

        if windowTiler.screenRecordingGranted {
            Text("Screen Recording Permission: Granted")
        } else {
            Button("Grant Screen Recording Permission") {
                windowTiler.requestScreenRecordingPermission(openSettingsIfDenied: true)
            }
        }

        Divider()

        Button("Quit Tile") {
            NSApplication.shared.terminate(nil)
        }
        .keyboardShortcut("q")
    }

    private var visualModeShortcutLabel: String {
        if hotKeyPreferences.recordingTarget == .visualMode {
            return "Visual mode shortcut: Type shortcut…"
        }
        return "Visual mode shortcut: \(hotKeyPreferences.visualMode.displayName)"
    }

    private var focusedVisualModeShortcutLabel: String {
        if hotKeyPreferences.recordingTarget == .focusedVisualMode {
            return "Focused window shortcut: Type shortcut…"
        }
        return "Focused window shortcut: \(hotKeyPreferences.focusedVisualMode.displayName)"
    }
}

#Preview {
    ContentView()
}
