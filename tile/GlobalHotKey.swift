import AppKit
import Carbon
import Observation

private let tileLeftHotKeyID = EventHotKeyID(
    signature: OSType(0x54494C45),
    id: 1
)

private let visualModeHotKeyID = EventHotKeyID(
    signature: OSType(0x54494C45),
    id: 2
)

private let focusedVisualModeHotKeyID = EventHotKeyID(
    signature: OSType(0x54494C45),
    id: 3
)

struct HotKeyShortcut: Codable, Equatable {
    let keyCode: UInt32
    let modifiers: UInt32
    let keyLabel: String

    static let visualModeDefault = HotKeyShortcut(
        keyCode: UInt32(kVK_Space),
        modifiers: UInt32(controlKey | optionKey),
        keyLabel: "Space"
    )
    static let focusedVisualModeDefault = HotKeyShortcut(
        keyCode: UInt32(kVK_Return),
        modifiers: UInt32(controlKey | optionKey),
        keyLabel: "Return"
    )

    var displayName: String {
        var result = ""
        if modifiers & UInt32(controlKey) != 0 { result += "⌃" }
        if modifiers & UInt32(optionKey) != 0 { result += "⌥" }
        if modifiers & UInt32(shiftKey) != 0 { result += "⇧" }
        if modifiers & UInt32(cmdKey) != 0 { result += "⌘" }
        return result + keyLabel
    }

    init(event: NSEvent) {
        keyCode = UInt32(event.keyCode)
        var carbonModifiers: UInt32 = 0
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        if flags.contains(.control) { carbonModifiers |= UInt32(controlKey) }
        if flags.contains(.option) { carbonModifiers |= UInt32(optionKey) }
        if flags.contains(.shift) { carbonModifiers |= UInt32(shiftKey) }
        if flags.contains(.command) { carbonModifiers |= UInt32(cmdKey) }
        modifiers = carbonModifiers
        keyLabel = Self.label(for: event)
    }

    private init(keyCode: UInt32, modifiers: UInt32, keyLabel: String) {
        self.keyCode = keyCode
        self.modifiers = modifiers
        self.keyLabel = keyLabel
    }

    private static func label(for event: NSEvent) -> String {
        switch Int(event.keyCode) {
        case kVK_Space: return "Space"
        case kVK_Return: return "Return"
        case kVK_Tab: return "Tab"
        case kVK_Escape: return "Escape"
        case kVK_Delete: return "Delete"
        case kVK_ForwardDelete: return "Forward Delete"
        case kVK_LeftArrow: return "←"
        case kVK_RightArrow: return "→"
        case kVK_UpArrow: return "↑"
        case kVK_DownArrow: return "↓"
        default:
            return event.charactersIgnoringModifiers?.uppercased() ?? "Key (event.keyCode)"
        }
    }
}

@MainActor
@Observable
final class HotKeyPreferences {
    enum Target {
        case visualMode
        case focusedVisualMode
    }

    static let shared = HotKeyPreferences()

    private static let visualModeKey = "tile.hotKey.visualMode"
    private static let focusedVisualModeKey = "tile.hotKey.focusedVisualMode"

    private(set) var visualMode: HotKeyShortcut
    private(set) var focusedVisualMode: HotKeyShortcut
    private(set) var recordingTarget: Target?

    private var localMonitor: Any?
    private var globalMonitor: Any?
    var shortcutsDidChange: (() -> Void)?

    private init() {
        visualMode = Self.load(Self.visualModeKey, default: .visualModeDefault)
        focusedVisualMode = Self.load(
            Self.focusedVisualModeKey,
            default: .focusedVisualModeDefault
        )
    }

    func startRecording(_ target: Target) {
        stopRecording()
        recordingTarget = target
        localMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            MainActor.assumeIsolated {
                self?.capture(event)
            }
            return nil
        }
        globalMonitor = NSEvent.addGlobalMonitorForEvents(matching: .keyDown) { [weak self] event in
            Task { @MainActor in
                self?.capture(event)
            }
        }
    }

    func stopRecording() {
        if let localMonitor {
            NSEvent.removeMonitor(localMonitor)
            self.localMonitor = nil
        }
        if let globalMonitor {
            NSEvent.removeMonitor(globalMonitor)
            self.globalMonitor = nil
        }
        recordingTarget = nil
    }

    private func capture(_ event: NSEvent) {
        guard let recordingTarget else { return }
        if event.keyCode == UInt16(kVK_Escape) {
            stopRecording()
            return
        }

        let shortcut = HotKeyShortcut(event: event)
        guard shortcut.modifiers != 0 else { return }

        switch recordingTarget {
        case .visualMode:
            visualMode = shortcut
            Self.save(shortcut, key: Self.visualModeKey)
        case .focusedVisualMode:
            focusedVisualMode = shortcut
            Self.save(shortcut, key: Self.focusedVisualModeKey)
        }
        stopRecording()
        shortcutsDidChange?()
    }

    private static func load(_ key: String, default defaultValue: HotKeyShortcut) -> HotKeyShortcut {
        guard
            let data = UserDefaults.standard.data(forKey: key),
            let shortcut = try? JSONDecoder().decode(HotKeyShortcut.self, from: data)
        else {
            return defaultValue
        }
        return shortcut
    }

    private static func save(_ shortcut: HotKeyShortcut, key: String) {
        guard let data = try? JSONEncoder().encode(shortcut) else { return }
        UserDefaults.standard.set(data, forKey: key)
    }
}

nonisolated private func handleHotKey(
    _: EventHandlerCallRef?,
    event: EventRef?,
    _: UnsafeMutableRawPointer?
) -> OSStatus {
    var hotKeyID = EventHotKeyID()
    let status = GetEventParameter(
        event,
        EventParamName(kEventParamDirectObject),
        EventParamType(typeEventHotKeyID),
        nil,
        MemoryLayout<EventHotKeyID>.size,
        nil,
        &hotKeyID
    )

    guard status == noErr else { return OSStatus(eventNotHandledErr) }

    let identifier = hotKeyID.id
    Task { @MainActor in
        switch identifier {
        case tileLeftHotKeyID.id:
            WindowTiler.shared.tileFocusedWindowToLeftHalf()
        case visualModeHotKeyID.id:
            VisualModeController.shared.start()
        case focusedVisualModeHotKeyID.id:
            VisualModeController.shared.startWithFocusedWindow()
        default:
            break
        }
    }
    return noErr
}

@MainActor
final class GlobalHotKey {
    private var eventHandler: EventHandlerRef?
    private var tileLeftHotKey: EventHotKeyRef?
    private var visualModeHotKey: EventHotKeyRef?
    private var focusedVisualModeHotKey: EventHotKeyRef?

    init() {
        var eventType = EventTypeSpec(
            eventClass: OSType(kEventClassKeyboard),
            eventKind: UInt32(kEventHotKeyPressed)
        )
        InstallEventHandler(
            GetApplicationEventTarget(),
            handleHotKey,
            1,
            &eventType,
            nil,
            &eventHandler
        )
        registerHotKeys()
        HotKeyPreferences.shared.shortcutsDidChange = { [weak self] in
            self?.registerActivationHotKeys()
        }
    }

    deinit {
        if let tileLeftHotKey { UnregisterEventHotKey(tileLeftHotKey) }
        if let visualModeHotKey { UnregisterEventHotKey(visualModeHotKey) }
        if let focusedVisualModeHotKey { UnregisterEventHotKey(focusedVisualModeHotKey) }
        if let eventHandler { RemoveEventHandler(eventHandler) }
    }

    private func registerHotKeys() {
        RegisterEventHotKey(
            UInt32(kVK_LeftArrow),
            UInt32(controlKey | optionKey),
            tileLeftHotKeyID,
            GetApplicationEventTarget(),
            0,
            &tileLeftHotKey
        )
        registerActivationHotKeys()
    }

    private func registerActivationHotKeys() {
        if let visualModeHotKey { UnregisterEventHotKey(visualModeHotKey) }
        if let focusedVisualModeHotKey { UnregisterEventHotKey(focusedVisualModeHotKey) }
        visualModeHotKey = nil
        focusedVisualModeHotKey = nil

        let preferences = HotKeyPreferences.shared
        RegisterEventHotKey(
            preferences.visualMode.keyCode,
            preferences.visualMode.modifiers,
            visualModeHotKeyID,
            GetApplicationEventTarget(),
            0,
            &visualModeHotKey
        )
        RegisterEventHotKey(
            preferences.focusedVisualMode.keyCode,
            preferences.focusedVisualMode.modifiers,
            focusedVisualModeHotKeyID,
            GetApplicationEventTarget(),
            0,
            &focusedVisualModeHotKey
        )
    }
}
