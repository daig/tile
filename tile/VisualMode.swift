import AppKit
import Carbon
import CoreGraphics
import ScreenCaptureKit
import SwiftUI

private struct EventTapKey: @unchecked Sendable {
    let event: NSEvent
}

nonisolated private func visualModeEventTapCallback(
    proxy: CGEventTapProxy,
    type: CGEventType,
    event: CGEvent,
    userInfo: UnsafeMutableRawPointer?
) -> Unmanaged<CGEvent>? {
    guard let userInfo else { return Unmanaged.passUnretained(event) }
    let controller = Unmanaged<VisualModeController>.fromOpaque(userInfo).takeUnretainedValue()

    if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
        Task { @MainActor in controller.enableEventTap() }
        return Unmanaged.passUnretained(event)
    }
    guard type == .keyDown || type == .keyUp else {
        return Unmanaged.passUnretained(event)
    }
    // Allow only the synthetic Control-number Mission Control shortcut through.
    let keyCode = event.getIntegerValueField(.keyboardEventKeycode)
    let numberKeyCodes: Set<Int64> = [18, 19, 20, 21, 23, 22, 26, 28, 25]
    if event.flags.contains(.maskControl), numberKeyCodes.contains(keyCode) {
        return Unmanaged.passUnretained(event)
    }
    if type == .keyDown, let keyEvent = NSEvent(cgEvent: event) {
        let transferableKey = EventTapKey(event: keyEvent)
        Task { @MainActor in controller.handleEventTapKey(transferableKey.event) }
    }
    return nil
}

struct WindowTarget: Identifiable {
    let id: CGWindowID
    let processIdentifier: pid_t
    let frame: CGRect
    let title: String
    let handle: String
    var thumbnail: CGImage?
}

private struct MinimizedWindowTarget: Identifiable {
    let id: String
    let processIdentifier: pid_t
    let frame: CGRect
    let title: String
    let applicationName: String
    let handle: String
    let icon: NSImage?
}

private struct MinimizedWindowGroup: Identifiable {
    let id: String
    let applicationName: String
    let handle: String
    let icon: NSImage?
    let windows: [MinimizedWindowTarget]
}

private struct GridCell: Equatable {
    let row: Int
    let column: Int
}

private enum GridAxis {
    case row
    case column
}

private struct GridProfile {
    let name: String
    let rowCount: Int
    let columnCount: Int
    let effectiveSize: CGSize

    static func forScreen(_ screen: NSScreen) -> GridProfile {
        profiles.min { left, right in
            left.distance(to: screen.frame.size) < right.distance(to: screen.frame.size)
        } ?? profiles[2]
    }

    private static let profiles = [
        GridProfile(
            name: "Larger Text · 1312×848 · 3×2",
            rowCount: 2, columnCount: 3, effectiveSize: CGSize(width: 1312, height: 848)
        ),
        GridProfile(
            name: "1496×967 · 3×3",
            rowCount: 3, columnCount: 3, effectiveSize: CGSize(width: 1496, height: 967)
        ),
        GridProfile(
            name: "Default · 1728×1117 · 4×3",
            rowCount: 3, columnCount: 4, effectiveSize: CGSize(width: 1728, height: 1117)
        ),
        GridProfile(
            name: "1800×1169 · 4×4",
            rowCount: 4, columnCount: 4, effectiveSize: CGSize(width: 1800, height: 1169)
        ),
        GridProfile(
            name: "More Space · 2056×1329 · 4×4",
            rowCount: 4, columnCount: 4, effectiveSize: CGSize(width: 2056, height: 1329)
        )
    ]

    private func distance(to size: CGSize) -> CGFloat {
        hypot(effectiveSize.width - size.width, effectiveSize.height - size.height)
    }
}

private enum VisualModePhase {
    case choosingWindow
    case choosingCell
}

private enum WindowPickerAction: Equatable {
    case arrange
    case minimize
    case close
}

private struct OverlaySnapshot {
    let phase: VisualModePhase
    let windows: [WindowTarget]
    let minimizedWindows: [MinimizedWindowTarget]
    let minimizedWindowGroups: [MinimizedWindowGroup]
    let selectedMinimizedGroupID: String?
    let selectedWindow: WindowTarget?
    let typedHandle: String
    let pendingRow: Int?
    let pendingColumn: Int?
    let startCell: GridCell?
    let rowCharacters: [Character]
    let columnCharacters: [Character]
    let thirdRowCharacters: [Character]
    let thirdColumnCharacters: [Character]
    let rowDivisionCount: Int?
    let columnDivisionCount: Int?
    let assignments: [CGWindowID: GridAssignment]
    let screenFrame: CGRect
    let workspaceNumber: Int?
    let workspaceTransitionPending: Bool
    let windowPickerAction: WindowPickerAction
    let removingWindows: [CGWindowID: WindowPickerAction]
    let selectingMinimizedWindow: Bool
    let conflictOccupiedFrames: [CGRect]
    let currentConflictFrame: CGRect?
    let potentialConflictFrames: [CGRect]
    let conflictQueueCount: Int
    let conflictQueueTotal: Int
}

@MainActor
final class VisualModeController {
    static let shared = VisualModeController()

    private var handleCharacters = Array("ASDFGHJKL")
    private var rowCharacters = Array("ASDF")
    private var columnCharacters = Array("JKL;")
    private var thirdRowCharacters = Array("UIO")
    private var thirdColumnCharacters = Array("QWE")

    private var phase = VisualModePhase.choosingWindow
    private var windows: [WindowTarget] = []
    private var minimizedWindows: [MinimizedWindowTarget] = []
    private var minimizedWindowGroups: [MinimizedWindowGroup] = []
    private var minimizedAccessibilityWindows: [String: AXUIElement] = [:]
    private var selectedMinimizedGroupID: String?
    private var selectedWindow: WindowTarget?
    private var selectedMinimizedWindow: MinimizedWindowTarget?
    private var windowPickerAction = WindowPickerAction.arrange
    private var removingWindows: [CGWindowID: WindowPickerAction] = [:]
    private var typedHandle = ""
    private var selectingMinimizedWindow = false
    private var conflictQueue: [WindowTarget] = []
    private var conflictOccupiedFrames: [CGRect] = []
    private var conflictQueueTotal = 0
    private var pendingRow: Int?
    private var pendingColumn: Int?
    private var startCell: GridCell?
    private var startCellLastAxis: GridAxis?
    private var rowDivisionCount: Int?
    private var columnDivisionCount: Int?
    private var workspaceNumber: Int?
    private var workspaceSwitchTask: Task<Void, Never>?
    private var workspaceObserver: NSObjectProtocol?
    private var workspaceTransitionPending = false
    private var gridProfile = GridProfile.forScreen(NSScreen.main ?? NSScreen.screens[0])
    private var panels: [VisualModePanel] = []
    private var previouslyActiveApplication: NSRunningApplication?
    private var eventTap: CFMachPort?
    private var eventTapSource: CFRunLoopSource?
    private var hasRequestedScreenRecording = false

    private init() {}

    func start() {
        start(selectFocusedWindow: false)
    }

    func startWithFocusedWindow() {
        start(selectFocusedWindow: true)
    }

    private func start(selectFocusedWindow: Bool) {
        guard WindowTiler.shared.isAccessibilityGranted else {
            WindowTiler.shared.requestAccessibilityPermission()
            return
        }
        if !selectFocusedWindow,
           !WindowTiler.shared.isScreenRecordingGranted,
           !hasRequestedScreenRecording {
            hasRequestedScreenRecording = true
            if !WindowTiler.shared.requestScreenRecordingPermission() {
                return
            }
        }

        let entryApplication = NSWorkspace.shared.frontmostApplication
        stop(restoreFocus: false)
        let grammarKeys = GrammarKeys.current()
        let reservedModeCharacters: Set<Character> = ["C", "M", "N"]
        let availableHandles = grammarKeys.handles.filter {
            !reservedModeCharacters.contains($0)
        }
        handleCharacters = availableHandles.isEmpty ? Array("ASDFGHJKL") : availableHandles
        columnCharacters = grammarKeys.columns
        rowCharacters = grammarKeys.rows
        thirdColumnCharacters = grammarKeys.thirdColumns
        thirdRowCharacters = grammarKeys.thirdRows
        previouslyActiveApplication = entryApplication
        windows = discoverWindows()
        discoverMinimizedWindows()

        guard !windows.isEmpty || !minimizedWindows.isEmpty else {
            NSSound.beep()
            return
        }

        phase = .choosingWindow
        selectedWindow = nil
        selectedMinimizedWindow = nil
        windowPickerAction = .arrange
        removingWindows = [:]
        typedHandle = ""
        selectingMinimizedWindow = false
        selectedMinimizedGroupID = nil
        conflictQueue = []
        conflictOccupiedFrames = []
        conflictQueueTotal = 0
        pendingRow = nil
        pendingColumn = nil
        startCell = nil
        startCellLastAxis = nil
        rowDivisionCount = nil
        columnDivisionCount = nil
        workspaceNumber = nil
        if selectFocusedWindow {
            guard let focusedWindow = focusedWindowTarget() else {
                NSSound.beep()
                return
            }
            selectedWindow = focusedWindow
            let screen = NSScreen.screens[screenIndex(containing: focusedWindow.frame)]
            gridProfile = GridProfile.forScreen(screen)
            phase = .choosingCell
        }
        makePanels()
        NSRunningApplication.current.activate()
        panels.first?.makeKeyAndOrderFront(nil)
        installEventTap()

        Task {
            await captureThumbnails()
        }
    }

    private func focusedWindowTarget() -> WindowTarget? {
        guard let application = previouslyActiveApplication else { return nil }
        let candidates = windows.filter { $0.processIdentifier == application.processIdentifier }
        guard !candidates.isEmpty else { return nil }
        let applicationElement = AXUIElementCreateApplication(application.processIdentifier)
        if let focusedReference = accessibilityArray(
            applicationElement,
            attribute: kAXFocusedWindowAttribute
        ), CFGetTypeID(focusedReference) == AXUIElementGetTypeID() {
            let focusedElement = unsafeBitCast(focusedReference, to: AXUIElement.self)
            if let match = bestWindowTarget(
                for: focusedElement,
                among: candidates
            ) {
                return match
            }
        }

        if let applicationWindows = accessibilityArray(
            applicationElement,
            attribute: kAXWindowsAttribute
        ) as? [AXUIElement] {
            for element in applicationWindows where
                accessibilityBoolean(element, attribute: kAXMainAttribute)
                    || accessibilityBoolean(element, attribute: kAXFocusedAttribute) {
                if let match = bestWindowTarget(for: element, among: candidates) {
                    return match
                }
            }
        }

        let options: CGWindowListOption = [.optionOnScreenOnly, .excludeDesktopElements]
        if let descriptions = CGWindowListCopyWindowInfo(options, kCGNullWindowID)
            as? [[String: Any]],
           let frontmostWindowID = descriptions.first(where: { description in
               (description[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value
                   == application.processIdentifier
                   && (description[kCGWindowLayer as String] as? NSNumber)?.intValue == 0
           }).flatMap({ description in
               (description[kCGWindowNumber as String] as? NSNumber).map {
                   CGWindowID($0.uint32Value)
               }
           }),
           let match = candidates.first(where: { $0.id == frontmostWindowID }) {
            return match
        }
        return candidates.first
    }

    private func bestWindowTarget(
        for element: AXUIElement,
        among candidates: [WindowTarget]
    ) -> WindowTarget? {
        let focusedFrame = accessibilityFrame(element)
        let focusedTitle = accessibilityString(element, attribute: kAXTitleAttribute)
        return candidates.min { left, right in
            let leftTitlePenalty: CGFloat = left.title == focusedTitle ? 0 : 100_000
            let rightTitlePenalty: CGFloat = right.title == focusedTitle ? 0 : 100_000
            return leftTitlePenalty + frameDistance(left.frame, focusedFrame)
                < rightTitlePenalty + frameDistance(right.frame, focusedFrame)
        }
    }

    private func frameDistance(_ frame: CGRect, _ target: CGRect?) -> CGFloat {
        guard let target else { return 0 }
        return abs(frame.minX - target.minX)
            + abs(frame.minY - target.minY)
            + abs(frame.width - target.width)
            + abs(frame.height - target.height)
    }

    func stop(restoreFocus: Bool = true) {
        workspaceSwitchTask?.cancel()
        workspaceSwitchTask = nil
        removeWorkspaceObserver()
        workspaceTransitionPending = false
        removeEventTap()
        panels.forEach { $0.orderOut(nil) }
        panels.removeAll()

        if restoreFocus {
            previouslyActiveApplication?.activate()
        }
        previouslyActiveApplication = nil
    }

    private func discoverWindows() -> [WindowTarget] {
        let options: CGWindowListOption = [.optionOnScreenOnly, .excludeDesktopElements]
        guard let descriptions = CGWindowListCopyWindowInfo(
            options,
            kCGNullWindowID
        ) as? [[String: Any]] else {
            return []
        }

        let ownProcessIdentifier = ProcessInfo.processInfo.processIdentifier
        let candidates = descriptions.compactMap { description -> (pid_t, CGWindowID, CGRect, String)? in
            guard
                let layer = description[kCGWindowLayer as String] as? NSNumber,
                layer.intValue == 0,
                let process = description[kCGWindowOwnerPID as String] as? NSNumber,
                process.int32Value != ownProcessIdentifier,
                let number = description[kCGWindowNumber as String] as? NSNumber,
                let bounds = description[kCGWindowBounds as String] as? [String: Any],
                let coreGraphicsFrame = CGRect(
                    dictionaryRepresentation: bounds as CFDictionary
                ),
                coreGraphicsFrame.width >= 100,
                coreGraphicsFrame.height >= 80,
                let alpha = description[kCGWindowAlpha as String] as? NSNumber,
                alpha.doubleValue > 0
            else {
                return nil
            }

            let title = description[kCGWindowName as String] as? String
                ?? description[kCGWindowOwnerName as String] as? String
                ?? ""
            return (
                process.int32Value,
                CGWindowID(number.uint32Value),
                appKitFrame(fromCoreGraphicsFrame: coreGraphicsFrame),
                title
            )
        }
        .sorted { left, right in
            let leftScreen = screenIndex(containing: left.2)
            let rightScreen = screenIndex(containing: right.2)
            if leftScreen != rightScreen {
                return leftScreen < rightScreen
            }
            if abs(left.2.maxY - right.2.maxY) > 24 {
                return left.2.maxY > right.2.maxY
            }
            return left.2.minX < right.2.minX
        }

        let handleLength = requiredHandleLength(for: candidates.count)
        return candidates.enumerated().map { index, candidate in
            WindowTarget(
                id: candidate.1,
                processIdentifier: candidate.0,
                frame: candidate.2,
                title: candidate.3,
                handle: handle(for: index, length: handleLength),
                thumbnail: nil
            )
        }
    }

    private func discoverMinimizedWindows() {
        var targets: [MinimizedWindowTarget] = []
        var elements: [String: AXUIElement] = [:]
        let ownProcessIdentifier = ProcessInfo.processInfo.processIdentifier

        for application in NSWorkspace.shared.runningApplications where
            application.processIdentifier != ownProcessIdentifier
                && application.activationPolicy == .regular {
            let applicationElement = AXUIElementCreateApplication(application.processIdentifier)
            guard let applicationWindows = accessibilityArray(
                applicationElement,
                attribute: kAXWindowsAttribute
            ) as? [AXUIElement] else {
                continue
            }

            for (index, windowElement) in applicationWindows.enumerated() {
                guard accessibilityBoolean(windowElement, attribute: kAXMinimizedAttribute) else {
                    continue
                }
                let title = accessibilityString(windowElement, attribute: kAXTitleAttribute)
                let frame = accessibilityFrame(windowElement) ?? .zero
                let identifier = "\(application.processIdentifier)-\(index)-\(title)"
                targets.append(MinimizedWindowTarget(
                    id: identifier,
                    processIdentifier: application.processIdentifier,
                    frame: frame,
                    title: title,
                    applicationName: application.localizedName ?? "Application",
                    handle: "",
                    icon: application.icon
                ))
                elements[identifier] = windowElement
            }
        }

        targets.sort {
            if $0.applicationName != $1.applicationName {
                return $0.applicationName.localizedCaseInsensitiveCompare($1.applicationName) == .orderedAscending
            }
            return $0.title.localizedCaseInsensitiveCompare($1.title) == .orderedAscending
        }
        let handleLength = requiredHandleLength(for: targets.count)
        minimizedWindows = targets.enumerated().map { index, target in
            MinimizedWindowTarget(
                id: target.id,
                processIdentifier: target.processIdentifier,
                frame: target.frame,
                title: target.title,
                applicationName: target.applicationName,
                handle: handle(for: index, length: handleLength),
                icon: target.icon
            )
        }
        let groupedTargets = Dictionary(grouping: minimizedWindows, by: \.applicationName)
        let sortedGroupNames = groupedTargets.keys.sorted {
            $0.localizedCaseInsensitiveCompare($1) == .orderedAscending
        }
        let groupHandleLength = requiredHandleLength(for: sortedGroupNames.count)
        minimizedWindowGroups = sortedGroupNames.enumerated().map { index, applicationName in
            let groupWindows = groupedTargets[applicationName] ?? []
            let windowHandleLength = requiredHandleLength(for: groupWindows.count)
            let windows = groupWindows.enumerated().map { windowIndex, target in
                MinimizedWindowTarget(
                    id: target.id,
                    processIdentifier: target.processIdentifier,
                    frame: target.frame,
                    title: target.title,
                    applicationName: target.applicationName,
                    handle: handle(for: windowIndex, length: windowHandleLength),
                    icon: target.icon
                )
            }
            return MinimizedWindowGroup(
                id: applicationName,
                applicationName: applicationName,
                handle: handle(for: index, length: groupHandleLength),
                icon: windows.first?.icon,
                windows: windows
            )
        }
        minimizedWindows = minimizedWindowGroups.flatMap(\.windows)
        minimizedAccessibilityWindows = elements
    }

    private func accessibilityArray(_ element: AXUIElement, attribute: String) -> CFTypeRef? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, attribute as CFString, &value) == .success else {
            return nil
        }
        return value
    }

    private func accessibilityString(_ element: AXUIElement, attribute: String) -> String {
        accessibilityArray(element, attribute: attribute) as? String ?? ""
    }

    private func accessibilityBoolean(_ element: AXUIElement, attribute: String) -> Bool {
        (accessibilityArray(element, attribute: attribute) as? NSNumber)?.boolValue ?? false
    }

    private func accessibilityFrame(_ element: AXUIElement) -> CGRect? {
        guard
            let positionReference = accessibilityArray(element, attribute: kAXPositionAttribute),
            let sizeReference = accessibilityArray(element, attribute: kAXSizeAttribute),
            CFGetTypeID(positionReference) == AXValueGetTypeID(),
            CFGetTypeID(sizeReference) == AXValueGetTypeID()
        else { return nil }
        let positionValue = unsafeBitCast(positionReference, to: AXValue.self)
        let sizeValue = unsafeBitCast(sizeReference, to: AXValue.self)
        var position = CGPoint.zero
        var size = CGSize.zero
        guard AXValueGetValue(positionValue, .cgPoint, &position),
              AXValueGetValue(sizeValue, .cgSize, &size) else { return nil }
        return appKitFrame(fromCoreGraphicsFrame: CGRect(origin: position, size: size))
    }

    private func captureThumbnails() async {
        guard WindowTiler.shared.isScreenRecordingGranted else {
            return
        }
        do {
            let content = try await SCShareableContent.excludingDesktopWindows(
                true,
                onScreenWindowsOnly: true
            )
            let shareableWindows = Dictionary(
                uniqueKeysWithValues: content.windows.map { ($0.windowID, $0) }
            )

            for index in windows.indices {
                guard let window = shareableWindows[windows[index].id] else {
                    continue
                }

                let filter = SCContentFilter(desktopIndependentWindow: window)
                let configuration = SCStreamConfiguration()
                let nativeScale = CGFloat(filter.pointPixelScale)
                let captureScale = previewCaptureScale(
                    for: windows[index],
                    nativeScale: nativeScale
                )
                configuration.width = max(1, Int((window.frame.width * captureScale).rounded()))
                configuration.height = max(1, Int((window.frame.height * captureScale).rounded()))
                configuration.scalesToFit = true
                configuration.preservesAspectRatio = true
                configuration.showsCursor = false

                if let image = try? await SCScreenshotManager.captureImage(
                    contentFilter: filter,
                    configuration: configuration
                ) {
                    windows[index].thumbnail = image
                    refreshPanels()
                }
            }
        } catch {
            NSSound.beep()
        }
    }

    private func previewCaptureScale(
        for window: WindowTarget,
        nativeScale: CGFloat
    ) -> CGFloat {
        guard let screen = NSScreen.screens.max(by: {
            $0.visibleFrame.intersection(window.frame).area
                < $1.visibleFrame.intersection(window.frame).area
        }) else {
            return nativeScale
        }

        let screenWindows = windows.filter {
            $0.frame.intersection(screen.visibleFrame).area > 0
        }
        let availableFrame = CGRect(
            x: 48,
            y: 64,
            width: max(1, screen.visibleFrame.width - 96),
            height: max(1, screen.visibleFrame.height - 112)
        )
        guard let placement = MissionControlWindowPicker
            .placements(for: screenWindows, in: availableFrame)
            .first(where: { $0.window.id == window.id }) else {
            return nativeScale
        }

        let previewScale = min(
            placement.frame.width / max(window.frame.width, 1),
            placement.frame.height / max(window.frame.height, 1)
        ) * screen.backingScaleFactor
        return min(nativeScale, max(previewScale, 1))
    }

    private func requiredHandleLength(for count: Int) -> Int {
        var length = 1
        var capacity = handleCharacters.count
        while capacity < count {
            capacity *= handleCharacters.count
            length += 1
        }
        return length
    }

    private func handle(for index: Int, length: Int) -> String {
        var value = index
        var characters = Array(repeating: handleCharacters[0], count: length)
        for position in stride(from: length - 1, through: 0, by: -1) {
            characters[position] = handleCharacters[value % handleCharacters.count]
            value /= handleCharacters.count
        }
        return String(characters)
    }

    private func appKitFrame(fromCoreGraphicsFrame frame: CGRect) -> CGRect {
        guard let primaryScreen = NSScreen.screens.first else {
            return frame
        }
        return CGRect(
            x: frame.minX,
            y: primaryScreen.frame.maxY - frame.maxY,
            width: frame.width,
            height: frame.height
        )
    }

    private func screenIndex(containing frame: CGRect) -> Int {
        NSScreen.screens.indices.max {
            NSScreen.screens[$0].frame.intersection(frame).area
                < NSScreen.screens[$1].frame.intersection(frame).area
        } ?? 0
    }

    private func makePanels() {
        panels = NSScreen.screens.map { screen in
            let panel = VisualModePanel(
                contentRect: screen.visibleFrame,
                styleMask: .borderless,
                backing: .buffered,
                defer: false
            )
            panel.level = NSWindow.Level(
                rawValue: Int(CGWindowLevelForKey(.overlayWindow))
            )
            panel.backgroundColor = .clear
            panel.isOpaque = false
            panel.hasShadow = false
            panel.hidesOnDeactivate = false
            panel.ignoresMouseEvents = true
            panel.collectionBehavior = [
                .canJoinAllSpaces,
                .fullScreenAuxiliary,
                .stationary
            ]
            panel.onKeyDown = { [weak self] event in
                self?.handle(event)
            }
            panel.contentView = NSHostingView(
                rootView: VisualOverlayView(snapshot: snapshot(for: screen))
            )
            panel.orderFrontRegardless()
            return panel
        }
    }

    private func refreshPanels() {
        for (panel, screen) in zip(panels, NSScreen.screens) {
            panel.contentView = NSHostingView(
                rootView: VisualOverlayView(snapshot: snapshot(for: screen))
            )
        }
    }

    private func snapshot(for screen: NSScreen) -> OverlaySnapshot {
        return OverlaySnapshot(
            phase: phase,
            windows: windows.filter {
                $0.frame.intersection(screen.visibleFrame).area > 0
            },
            minimizedWindows: minimizedWindows,
            minimizedWindowGroups: minimizedWindowGroups,
            selectedMinimizedGroupID: selectedMinimizedGroupID,
            selectedWindow: selectedWindow,
            typedHandle: typedHandle,
            pendingRow: pendingRow,
            pendingColumn: pendingColumn,
            startCell: startCell,
            rowCharacters: rowCharacters,
            columnCharacters: columnCharacters,
            thirdRowCharacters: thirdRowCharacters,
            thirdColumnCharacters: thirdColumnCharacters,
            rowDivisionCount: rowDivisionCount,
            columnDivisionCount: columnDivisionCount,
            assignments: Dictionary(
                uniqueKeysWithValues: windows.compactMap { window in
                    TilingStore.shared.assignment(for: window).map {
                        (window.id, $0)
                    }
                }
            ),
            screenFrame: screen.visibleFrame,
            workspaceNumber: workspaceNumber,
            workspaceTransitionPending: workspaceTransitionPending,
            windowPickerAction: windowPickerAction,
            removingWindows: removingWindows,
            selectingMinimizedWindow: selectingMinimizedWindow,
            conflictOccupiedFrames: conflictOccupiedFrames.filter {
                $0.intersection(screen.visibleFrame).area > 0
            },
            currentConflictFrame: conflictQueueTotal > 0 ? selectedWindow?.frame : nil,
            potentialConflictFrames: conflictQueueTotal == 0 && phase == .choosingCell
                ? windows.filter {
                    $0.id != selectedWindow?.id
                        && $0.frame.intersection(screen.visibleFrame).area > 0
                }.map(\.frame)
                : [],
            conflictQueueCount: conflictQueue.count,
            conflictQueueTotal: conflictQueueTotal
        )
    }

    private func handle(_ event: NSEvent) {
        let modifiers = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        if phase == .choosingCell,
           modifiers.contains(.shift),
           modifiers.intersection([.command, .control, .option]).isEmpty,
           (event.keyCode == UInt16(kVK_Return)
               || event.keyCode == UInt16(kVK_ANSI_KeypadEnter)) {
            if let selectedMinimizedWindow {
                commitRestoredWindow(selectedMinimizedWindow) { window in
                    WindowTiler.shared.toggleFullScreen(window)
                }
            } else if let selectedWindow {
                stop(restoreFocus: false)
                WindowTiler.shared.toggleFullScreen(selectedWindow)
            } else {
                NSSound.beep()
            }
            return
        }

        let isReturn = event.keyCode == UInt16(kVK_Return)
            || event.keyCode == UInt16(kVK_ANSI_KeypadEnter)
        if isReturn,
           !modifiers.intersection([.command, .control, .option, .shift]).isEmpty {
            // The global focused-window entry chord is still physically down when
            // the event tap is installed. Never reinterpret its late/repeat Return
            // as an in-picker action; Shift-Return was handled above.
            return
        }

        if event.keyCode == UInt16(kVK_Escape) {
            stop(restoreFocus: workspaceNumber == nil)
            return
        }

        if isReturn {
            handleReturn()
            return
        }

        if event.keyCode == UInt16(kVK_Delete)
            || event.keyCode == UInt16(kVK_ForwardDelete) {
            handleDelete()
            return
        }

        let sequenceModifiers: NSEvent.ModifierFlags = [.command, .control, .option, .shift]
        if !modifiers.intersection(sequenceModifiers).isEmpty {
            NSSound.beep()
            return
        }

        switch phase {
        case .choosingWindow:
            if let workspace = workspaceNumber(for: event) {
                switchToWorkspace(workspace)
                return
            }
            guard let character = grammarCharacter(for: event) else {
                NSSound.beep()
                return
            }
            if typedHandle.isEmpty, !selectingMinimizedWindow {
                switch character {
                case "C":
                    setWindowPickerAction(.close)
                    return
                case "M":
                    setWindowPickerAction(.minimize)
                    return
                case "N":
                    guard windowPickerAction == .arrange else {
                        NSSound.beep()
                        return
                    }
                    selectingMinimizedWindow = true
                    refreshPanels()
                    return
                default:
                    break
                }
            }
            if selectingMinimizedWindow {
                guard windowPickerAction == .arrange else {
                    NSSound.beep()
                    return
                }
                handleMinimizedWindowCharacter(character)
            } else {
                handleWindowCharacter(character)
            }
        case .choosingCell:
            handleGridEvent(event)
        }
    }

    private func setWindowPickerAction(_ action: WindowPickerAction) {
        windowPickerAction = action
        typedHandle = ""
        selectingMinimizedWindow = false
        selectedMinimizedGroupID = nil
        refreshPanels()
    }

    fileprivate func handleEventTapKey(_ event: NSEvent) {
        handle(event)
    }

    fileprivate func enableEventTap() {
        if let eventTap {
            CGEvent.tapEnable(tap: eventTap, enable: true)
        }
    }

    private func installEventTap() {
        removeEventTap()
        let mask = (CGEventMask(1) << CGEventType.keyDown.rawValue)
            | (CGEventMask(1) << CGEventType.keyUp.rawValue)
        guard let tap = CGEvent.tapCreate(
            tap: .cgSessionEventTap,
            place: .headInsertEventTap,
            options: .defaultTap,
            eventsOfInterest: mask,
            callback: visualModeEventTapCallback,
            userInfo: Unmanaged.passUnretained(self).toOpaque()
        ) else {
            return
        }
        let source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0)
        eventTap = tap
        eventTapSource = source
        CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
        CGEvent.tapEnable(tap: tap, enable: true)
    }

    private func removeEventTap() {
        if let eventTapSource {
            CFRunLoopRemoveSource(CFRunLoopGetMain(), eventTapSource, .commonModes)
        }
        if let eventTap {
            CGEvent.tapEnable(tap: eventTap, enable: false)
        }
        eventTapSource = nil
        eventTap = nil
    }

    private func handleReturn() {
        if phase == .choosingWindow, workspaceNumber != nil {
            stop(restoreFocus: false)
            return
        }

        if phase == .choosingCell,
           pendingRow == nil,
           pendingColumn == nil,
           let startCell,
           let rowDivisionCount,
           let columnDivisionCount,
           let selectedWindow {
            placeWithoutResizing(
                selectedWindow,
                in: startCell,
                rowCount: rowDivisionCount,
                columnCount: columnDivisionCount
            )
            return
        }

        guard
            phase == .choosingCell,
            pendingRow == nil,
            pendingColumn == nil,
            startCell == nil,
            rowDivisionCount == nil,
            columnDivisionCount == nil,
            let selectedWindow
        else {
            NSSound.beep()
            return
        }

        if let selectedMinimizedWindow {
            commitRestoredWindow(selectedMinimizedWindow) { window in
                WindowTiler.shared.focus(window)
            }
        } else {
            stop(restoreFocus: false)
            WindowTiler.shared.focus(selectedWindow)
        }
    }

    private func placeWithoutResizing(
        _ window: WindowTarget,
        in cell: GridCell,
        rowCount: Int,
        columnCount: Int
    ) {
        let action: @MainActor (WindowTarget) -> Void = { [weak self] resolvedWindow in
            guard let self else { return }
            guard let destination = self.bestFloatingFrame(
                for: resolvedWindow,
                in: cell,
                rowCount: rowCount,
                columnCount: columnCount
            ) else {
                NSSound.beep()
                return
            }
            guard WindowTiler.shared.moveWithoutResizing(resolvedWindow, to: destination) else {
                return
            }
            if self.conflictQueueTotal > 0 {
                self.conflictOccupiedFrames.append(destination)
                self.advanceConflictQueue()
            } else {
                self.stop(restoreFocus: false)
                NSRunningApplication(processIdentifier: resolvedWindow.processIdentifier)?.activate()
            }
        }
        if let selectedMinimizedWindow {
            commitRestoredWindow(
                selectedMinimizedWindow,
                stopBeforeAction: false,
                action: action
            )
        } else {
            action(window)
        }
    }

    private func bestFloatingFrame(
        for window: WindowTarget,
        in cell: GridCell,
        rowCount: Int,
        columnCount: Int
    ) -> CGRect? {
        let screen = NSScreen.screens[screenIndex(containing: window.frame)]
        let screenFrame = screen.visibleFrame
        let cellWidth = screenFrame.width / CGFloat(columnCount)
        let cellHeight = screenFrame.height / CGFloat(rowCount)
        let cellFrame = CGRect(
            x: screenFrame.minX + CGFloat(cell.column) * cellWidth,
            y: screenFrame.maxY - CGFloat(cell.row + 1) * cellHeight,
            width: cellWidth,
            height: cellHeight
        )
        let size = window.frame.size
        let obstacles = floatingObstacles(for: window, on: screenFrame)
        var xPositions: Set<CGFloat> = [
            screenFrame.minX, screenFrame.maxX - size.width,
            cellFrame.minX, cellFrame.maxX - size.width,
            cellFrame.midX - size.width / 2
        ]
        var yPositions: Set<CGFloat> = [
            screenFrame.minY, screenFrame.maxY - size.height,
            cellFrame.minY, cellFrame.maxY - size.height,
            cellFrame.midY - size.height / 2
        ]
        for obstacle in obstacles {
            xPositions.insert(obstacle.minX - size.width)
            xPositions.insert(obstacle.maxX)
            yPositions.insert(obstacle.minY - size.height)
            yPositions.insert(obstacle.maxY)
        }

        let candidates = xPositions.flatMap { x in
            yPositions.map { y in
                CGRect(
                    x: x,
                    y: y,
                    width: size.width,
                    height: size.height
                )
            }
        }
        .filter { candidate in
            candidate.intersection(cellFrame).area > 1
                && !obstacles.contains { $0.intersection(candidate).area > 1 }
        }
        return candidates.max { left, right in
            floatingScore(
                left,
                cellFrame: cellFrame,
                screenFrame: screenFrame,
                originalFrame: window.frame
            ) < floatingScore(
                right,
                cellFrame: cellFrame,
                screenFrame: screenFrame,
                originalFrame: window.frame
            )
        }
    }

    private func floatingObstacles(for window: WindowTarget, on screenFrame: CGRect) -> [CGRect] {
        if conflictQueueTotal > 0 {
            return conflictOccupiedFrames
        }
        return windows.compactMap { candidate in
            guard candidate.id != window.id,
                  candidate.frame.intersection(screenFrame).area > 0 else { return nil }
            return candidate.frame
        }
    }

    private func floatingScore(
        _ frame: CGRect,
        cellFrame: CGRect,
        screenFrame: CGRect,
        originalFrame: CGRect
    ) -> CGFloat {
        let visibleRatio = frame.intersection(screenFrame).area / max(frame.area, 1)
        let cellCoverage = frame.intersection(cellFrame).area / max(cellFrame.area, 1)
        let movement = hypot(frame.midX - originalFrame.midX, frame.midY - originalFrame.midY)
        let normalizedMovement = movement / max(hypot(screenFrame.width, screenFrame.height), 1)
        return visibleRatio * 10_000 + cellCoverage * 100 - normalizedMovement
    }

    private func workspaceNumber(for event: NSEvent) -> Int? {
        guard !event.modifierFlags.contains(.control) else {
            return nil
        }
        return switch Int(event.keyCode) {
        case kVK_ANSI_1: 1
        case kVK_ANSI_2: 2
        case kVK_ANSI_3: 3
        case kVK_ANSI_4: 4
        case kVK_ANSI_5: 5
        case kVK_ANSI_6: 6
        case kVK_ANSI_7: 7
        case kVK_ANSI_8: 8
        case kVK_ANSI_9: 9
        default: nil
        }
    }

    private func switchToWorkspace(_ number: Int) {
        workspaceSwitchTask?.cancel()
        removeWorkspaceObserver()
        workspaceNumber = number
        typedHandle = ""
        selectingMinimizedWindow = false
        selectedWindow = nil
        selectedMinimizedWindow = nil
        workspaceTransitionPending = true
        windows = []
        minimizedWindows = []
        minimizedWindowGroups = []
        minimizedAccessibilityWindows = [:]
        selectedMinimizedGroupID = nil
        refreshPanels()

        workspaceObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.activeSpaceDidChangeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                try? await Task.sleep(for: .milliseconds(300))
                self?.completeWorkspaceSwitch()
            }
        }

        postControlKey(CGKeyCode(workspaceKeyCode(for: number)))
    }

    private func completeWorkspaceSwitch() {
        guard workspaceTransitionPending else { return }
        workspaceTransitionPending = false
        workspaceSwitchTask?.cancel()
        workspaceSwitchTask = nil
        removeWorkspaceObserver()

        windows = discoverWindows()
        discoverMinimizedWindows()
        refreshPanels()
        NSRunningApplication.current.activate()
        panels.first?.makeKeyAndOrderFront(nil)

        if windows.isEmpty && minimizedWindows.isEmpty {
            NSSound.beep()
            return
        }
        Task { await captureThumbnails() }
    }

    private func removeWorkspaceObserver() {
        guard let workspaceObserver else { return }
        NSWorkspace.shared.notificationCenter.removeObserver(workspaceObserver)
        self.workspaceObserver = nil
    }

    private func workspaceKeyCode(for number: Int) -> Int {
        let keyCodes = [
            kVK_ANSI_1, kVK_ANSI_2, kVK_ANSI_3,
            kVK_ANSI_4, kVK_ANSI_5, kVK_ANSI_6,
            kVK_ANSI_7, kVK_ANSI_8, kVK_ANSI_9
        ]
        return keyCodes[number - 1]
    }

    private func postControlKey(_ keyCode: CGKeyCode) {
        let source = CGEventSource(stateID: .hidSystemState)
        let keyDown = CGEvent(keyboardEventSource: source, virtualKey: keyCode, keyDown: true)
        let keyUp = CGEvent(keyboardEventSource: source, virtualKey: keyCode, keyDown: false)
        keyDown?.flags = .maskControl
        keyUp?.flags = .maskControl
        keyDown?.post(tap: .cghidEventTap)
        keyUp?.post(tap: .cghidEventTap)
    }

    private func grammarCharacter(for event: NSEvent) -> Character? {
        return event.charactersIgnoringModifiers?.uppercased().first
    }

    private func handleDelete() {
        switch phase {
        case .choosingWindow:
            if !typedHandle.isEmpty {
                typedHandle.removeLast()
                refreshPanels()
            } else if selectedMinimizedGroupID != nil {
                self.selectedMinimizedGroupID = nil
                refreshPanels()
            } else if windowPickerAction != .arrange || selectingMinimizedWindow {
                windowPickerAction = .arrange
                selectingMinimizedWindow = false
                refreshPanels()
            } else {
                stop(restoreFocus: workspaceNumber == nil)
            }
        case .choosingCell:
            if pendingRow != nil || pendingColumn != nil {
                if pendingRow != nil {
                    pendingRow = nil
                    if startCell == nil { rowDivisionCount = nil }
                } else {
                    pendingColumn = nil
                    if startCell == nil { columnDivisionCount = nil }
                }
                refreshPanels()
                return
            }
            if let startCell, let startCellLastAxis {
                self.startCell = nil
                self.startCellLastAxis = nil
                switch startCellLastAxis {
                case .row:
                    pendingColumn = startCell.column
                    rowDivisionCount = nil
                case .column:
                    pendingRow = startCell.row
                    columnDivisionCount = nil
                }
                refreshPanels()
                return
            }
            if conflictQueueTotal > 0 {
                stop(restoreFocus: false)
                return
            }
            phase = .choosingWindow
            selectedWindow = nil
            selectedMinimizedWindow = nil
            pendingRow = nil
            pendingColumn = nil
            startCell = nil
            startCellLastAxis = nil
            rowDivisionCount = nil
            columnDivisionCount = nil
            typedHandle = ""
            selectingMinimizedWindow = false
            refreshPanels()
        }
    }

    private func handleWindowCharacter(_ character: Character) {
        guard handleCharacters.contains(character) else {
            NSSound.beep()
            return
        }

        let candidatePrefix = typedHandle + String(character)
        let matchingWindows = windows.filter {
            $0.handle.hasPrefix(candidatePrefix)
        }

        guard !matchingWindows.isEmpty else {
            NSSound.beep()
            typedHandle = ""
            refreshPanels()
            return
        }

        typedHandle = candidatePrefix
        if let exactMatch = matchingWindows.first(where: {
            $0.handle == candidatePrefix
        }) {
            switch windowPickerAction {
            case .minimize:
                if WindowTiler.shared.minimize(exactMatch) {
                    animateWindowRemoval(exactMatch, action: .minimize)
                }
                return
            case .close:
                if WindowTiler.shared.close(exactMatch) {
                    animateWindowRemoval(exactMatch, action: .close)
                }
                return
            case .arrange:
                break
            }
            selectedWindow = exactMatch
            selectedMinimizedWindow = nil
            let screen = NSScreen.screens[screenIndex(containing: exactMatch.frame)]
            gridProfile = GridProfile.forScreen(screen)
            phase = .choosingCell
            pendingRow = nil
            pendingColumn = nil
            startCell = nil
            startCellLastAxis = nil
            rowDivisionCount = nil
            columnDivisionCount = nil
        }
        refreshPanels()
    }

    private func handleMinimizedWindowCharacter(_ character: Character) {
        guard handleCharacters.contains(character) else {
            NSSound.beep()
            return
        }

        selectingMinimizedWindow = true
        let candidatePrefix = typedHandle + String(character)
        if let selectedMinimizedGroupID,
           let group = minimizedWindowGroups.first(where: { $0.id == selectedMinimizedGroupID }) {
            let matchingWindows = group.windows.filter { $0.handle.hasPrefix(candidatePrefix) }
            guard !matchingWindows.isEmpty else {
                rejectMinimizedPrefix()
                return
            }
            typedHandle = candidatePrefix
            if let exactMatch = matchingWindows.first(where: { $0.handle == candidatePrefix }) {
                selectMinimizedWindowForGrid(exactMatch)
            } else {
                refreshPanels()
            }
            return
        }

        let matchingGroups = minimizedWindowGroups.filter {
            $0.handle.hasPrefix(candidatePrefix)
        }
        guard !matchingGroups.isEmpty else {
            rejectMinimizedPrefix()
            return
        }
        typedHandle = candidatePrefix
        if let exactMatch = matchingGroups.first(where: { $0.handle == candidatePrefix }) {
            if exactMatch.windows.count == 1, let window = exactMatch.windows.first {
                selectMinimizedWindowForGrid(window)
            } else {
                selectedMinimizedGroupID = exactMatch.id
                typedHandle = ""
                refreshPanels()
            }
        } else {
            refreshPanels()
        }
    }

    private func rejectMinimizedPrefix() {
            NSSound.beep()
            typedHandle = ""
            refreshPanels()
    }

    private func selectMinimizedWindowForGrid(_ minimizedWindow: MinimizedWindowTarget) {
        selectedMinimizedWindow = minimizedWindow
        selectedWindow = WindowTarget(
            id: 0,
            processIdentifier: minimizedWindow.processIdentifier,
            frame: minimizedWindow.frame,
            title: minimizedWindow.title,
            handle: minimizedWindow.handle,
            thumbnail: nil
        )
        let screen = NSScreen.screens[screenIndex(containing: minimizedWindow.frame)]
        gridProfile = GridProfile.forScreen(screen)
        phase = .choosingCell
        pendingRow = nil
        pendingColumn = nil
        startCell = nil
        startCellLastAxis = nil
        rowDivisionCount = nil
        columnDivisionCount = nil
        typedHandle = ""
        selectingMinimizedWindow = false
        selectedMinimizedGroupID = nil
        refreshPanels()
    }

    private func commitRestoredWindow(
        _ minimizedWindow: MinimizedWindowTarget,
        stopBeforeAction: Bool = true,
        action: @escaping @MainActor (WindowTarget) -> Void
    ) {
        if stopBeforeAction {
            stop(restoreFocus: false)
        }
        Task { @MainActor [weak self] in
            guard let self,
                  let restoredWindow = await self.resolveRestoredWindow(minimizedWindow) else {
                NSSound.beep()
                return
            }
            action(restoredWindow)
        }
    }

    private func resolveRestoredWindow(
        _ minimizedWindow: MinimizedWindowTarget
    ) async -> WindowTarget? {
        guard let element = minimizedAccessibilityWindows[minimizedWindow.id],
              AXUIElementSetAttributeValue(
                  element,
                  kAXMinimizedAttribute as CFString,
                  kCFBooleanFalse
              ) == .success else {
            return nil
        }

        var consecutiveReadyChecks = 0
        for _ in 0..<40 {
            try? await Task.sleep(for: .milliseconds(50))
            let discovered = discoverWindows()
            guard let restored = bestRestoredWindow(for: minimizedWindow, among: discovered) else {
                consecutiveReadyChecks = 0
                continue
            }
            if WindowTiler.shared.isReadyForFrameMutation(restored) {
                consecutiveReadyChecks += 1
                if consecutiveReadyChecks >= 2 {
                    return restored
                }
            } else {
                consecutiveReadyChecks = 0
            }
        }
        return nil
    }

    private func bestRestoredWindow(
        for minimizedWindow: MinimizedWindowTarget,
        among candidates: [WindowTarget]
    ) -> WindowTarget? {
        let processWindows = candidates.filter {
            $0.processIdentifier == minimizedWindow.processIdentifier
        }
        return processWindows.min { left, right in
            restoredWindowScore(left, target: minimizedWindow)
                < restoredWindowScore(right, target: minimizedWindow)
        }
    }

    private func restoredWindowScore(
        _ window: WindowTarget,
        target: MinimizedWindowTarget
    ) -> CGFloat {
        let titlePenalty: CGFloat = window.title == target.title ? 0 : 100_000
        return titlePenalty
            + abs(window.frame.minX - target.frame.minX)
            + abs(window.frame.minY - target.frame.minY)
            + abs(window.frame.width - target.frame.width)
            + abs(window.frame.height - target.frame.height)
    }

    private func preservingThumbnails(in discovered: [WindowTarget]) -> [WindowTarget] {
        let thumbnails = Dictionary(uniqueKeysWithValues: windows.compactMap { window in
            window.thumbnail.map { (window.id, $0) }
        })
        return discovered.map { window in
            var result = window
            result.thumbnail = thumbnails[window.id]
            return result
        }
    }

    private func selectWindowForGrid(_ window: WindowTarget) {
        selectedWindow = window
        let screen = NSScreen.screens[screenIndex(containing: window.frame)]
        gridProfile = GridProfile.forScreen(screen)
        phase = .choosingCell
        pendingRow = nil
        pendingColumn = nil
        startCell = nil
        startCellLastAxis = nil
        rowDivisionCount = nil
        columnDivisionCount = nil
        refreshPanels()
    }

    private func animateWindowRemoval(
        _ window: WindowTarget,
        action: WindowPickerAction
    ) {
        removingWindows[window.id] = action
        typedHandle = ""
        selectedWindow = nil
        refreshPanels()
        Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(260))
            self?.removeWindowFromPicker(window)
        }
    }

    private func removeWindowFromPicker(_ window: WindowTarget) {
        let completedAction = removingWindows.removeValue(forKey: window.id)
        windows.removeAll { $0.id == window.id }
        if completedAction == .minimize {
            discoverMinimizedWindows()
        }
        typedHandle = ""
        selectedWindow = nil
        refreshPanels()
        if windows.isEmpty && minimizedWindows.isEmpty {
            stop(restoreFocus: false)
        }
    }

    private func handleGridEvent(_ event: NSEvent) {
        let keyCode = event.keyCode
        let enteredAxis: GridAxis
        if pendingColumn == nil,
           let coordinate = gridCoordinate(
               for: keyCode,
               quarterKeys: GrammarKeys.columnKeyCodes,
               thirdKeys: GrammarKeys.thirdColumnKeyCodes,
               lockedDivisionCount: columnDivisionCount
           ) {
            pendingColumn = coordinate.index
            columnDivisionCount = coordinate.divisionCount
            enteredAxis = .column
        } else if pendingRow == nil,
                  let coordinate = gridCoordinate(
                      for: keyCode,
                      quarterKeys: GrammarKeys.rowKeyCodes,
                      thirdKeys: GrammarKeys.thirdRowKeyCodes,
                      lockedDivisionCount: rowDivisionCount
                  ) {
            pendingRow = coordinate.index
            rowDivisionCount = coordinate.divisionCount
            enteredAxis = .row
        } else {
            NSSound.beep()
            return
        }

        guard let row = pendingRow, let column = pendingColumn else {
            refreshPanels()
            return
        }

        guard let selectedWindow else {
            NSSound.beep()
            phase = .choosingWindow
            self.selectedWindow = nil
            typedHandle = ""
            pendingRow = nil
            pendingColumn = nil
            refreshPanels()
            return
        }

        if conflictQueueTotal > 0,
           let rowDivisionCount,
           let columnDivisionCount {
            let firstRow = startCell.map { min($0.row, row) } ?? row
            let lastRow = startCell.map { max($0.row, row) } ?? row
            let firstColumn = startCell.map { min($0.column, column) } ?? column
            let lastColumn = startCell.map { max($0.column, column) } ?? column
            let candidateFrame = gridFrame(
                for: selectedWindow,
                firstRow: firstRow,
                lastRow: lastRow,
                firstColumn: firstColumn,
                lastColumn: lastColumn,
                rowCount: rowDivisionCount,
                columnCount: columnDivisionCount
            )
            if conflictOccupiedFrames.contains(where: {
                $0.intersection(candidateFrame).area > 1
            }) {
                NSSound.beep()
                pendingRow = nil
                pendingColumn = nil
                if startCell == nil {
                    self.rowDivisionCount = nil
                    self.columnDivisionCount = nil
                }
                refreshPanels()
                return
            }
        }

        let cell = GridCell(row: row, column: column)
        guard let startCell else {
            self.startCell = cell
            startCellLastAxis = enteredAxis
            pendingRow = nil
            pendingColumn = nil
            refreshPanels()
            return
        }

        guard let rowDivisionCount, let columnDivisionCount else {
            NSSound.beep()
            return
        }

        let tileAction: @MainActor (WindowTarget) -> Void = { [weak self] window in
            guard let self else { return }
            let firstRow = min(startCell.row, cell.row)
            let lastRow = max(startCell.row, cell.row)
            let firstColumn = min(startCell.column, cell.column)
            let lastColumn = max(startCell.column, cell.column)
            let destinationFrame = self.gridFrame(
                for: window,
                firstRow: firstRow, lastRow: lastRow,
                firstColumn: firstColumn, lastColumn: lastColumn,
                rowCount: rowDivisionCount,
                columnCount: columnDivisionCount
            )
            if self.conflictQueueTotal > 0,
               self.conflictOccupiedFrames.contains(where: {
                   $0.intersection(destinationFrame).area > 1
               }) {
                NSSound.beep()
                self.startCell = nil
                self.startCellLastAxis = nil
                self.pendingRow = nil
                self.pendingColumn = nil
                self.refreshPanels()
                return
            }
            let initialConflicts = self.conflictQueueTotal == 0
                ? self.conflicts(for: window, destinationFrame: destinationFrame)
                : []
            WindowTiler.shared.tile(
                window,
                fromRow: startCell.row,
                fromColumn: startCell.column,
                throughRow: cell.row,
                throughColumn: cell.column,
                rowCount: rowDivisionCount,
                columnCount: columnDivisionCount
            )
            NSRunningApplication(processIdentifier: window.processIdentifier)?.activate()
            if self.conflictQueueTotal > 0 {
                self.conflictOccupiedFrames.append(destinationFrame)
                self.advanceConflictQueue()
            } else if initialConflicts.isEmpty {
                self.stop(restoreFocus: false)
            } else {
                self.beginConflictResolution(
                    initialConflicts,
                    selectedWindow: window,
                    destinationFrame: destinationFrame
                )
            }
        }
        if let selectedMinimizedWindow {
            commitRestoredWindow(
                selectedMinimizedWindow,
                stopBeforeAction: false,
                action: tileAction
            )
        } else {
            tileAction(selectedWindow)
        }
    }

    private func gridFrame(
        for window: WindowTarget,
        firstRow: Int, lastRow: Int,
        firstColumn: Int, lastColumn: Int,
        rowCount: Int,
        columnCount: Int
    ) -> CGRect {
        let screen = NSScreen.screens[screenIndex(containing: window.frame)]
        let screenFrame = screen.visibleFrame
        let cellWidth = screenFrame.width / CGFloat(columnCount)
        let cellHeight = screenFrame.height / CGFloat(rowCount)
        return CGRect(
            x: screenFrame.minX + CGFloat(firstColumn) * cellWidth,
            y: screenFrame.maxY - CGFloat(lastRow + 1) * cellHeight,
            width: CGFloat(lastColumn - firstColumn + 1) * cellWidth,
            height: CGFloat(lastRow - firstRow + 1) * cellHeight
        )
    }

    private func conflicts(
        for selectedWindow: WindowTarget,
        destinationFrame: CGRect
    ) -> [WindowTarget] {
        let screen = NSScreen.screens[screenIndex(containing: selectedWindow.frame)]
        let screenFrame = screen.visibleFrame
        let screenWindows = windows.filter {
            $0.id != selectedWindow.id
                && $0.frame.intersection(screenFrame).area > 0
        }
        return screenWindows.filter {
            $0.frame.intersection(destinationFrame).area > 1
        }
    }

    private func beginConflictResolution(
        _ conflicts: [WindowTarget],
        selectedWindow: WindowTarget,
        destinationFrame: CGRect
    ) {
        let conflictIDs = Set(conflicts.map(\.id))
        let screen = NSScreen.screens[screenIndex(containing: selectedWindow.frame)]
        conflictOccupiedFrames = [destinationFrame] + windows.compactMap { window in
            guard window.id != selectedWindow.id,
                  !conflictIDs.contains(window.id),
                  window.frame.intersection(screen.visibleFrame).area > 0 else { return nil }
            return window.frame
        }
        conflictQueue = conflicts.sorted { $0.frame.area > $1.frame.area }
        conflictQueueTotal = conflictQueue.count
        advanceConflictQueue()
    }

    private func advanceConflictQueue() {
        guard !conflictQueue.isEmpty else {
            stop(restoreFocus: false)
            return
        }
        selectedWindow = conflictQueue.removeFirst()
        selectedMinimizedWindow = nil
        phase = .choosingCell
        pendingRow = nil
        pendingColumn = nil
        startCell = nil
        startCellLastAxis = nil
        rowDivisionCount = nil
        columnDivisionCount = nil
        refreshPanels()
    }

    private func gridCoordinate(
        for keyCode: UInt16,
        quarterKeys: [UInt16],
        thirdKeys: [UInt16],
        lockedDivisionCount: Int?
    ) -> (index: Int, divisionCount: Int)? {
        if lockedDivisionCount != 3,
           let index = quarterKeys.firstIndex(of: keyCode) {
            return (index, 4)
        }
        if lockedDivisionCount != 4,
           let index = thirdKeys.firstIndex(of: keyCode) {
            return (index, 3)
        }
        return nil
    }

}

private final class VisualModePanel: NSPanel {
    var onKeyDown: ((NSEvent) -> Void)?

    override var canBecomeKey: Bool {
        true
    }

    override var canBecomeMain: Bool {
        false
    }

    override func keyDown(with event: NSEvent) {
        onKeyDown?(event)
    }
}

private struct VisualOverlayView: View {
    let snapshot: OverlaySnapshot

    var body: some View {
        ZStack {
            if snapshot.workspaceTransitionPending {
                Color(nsColor: .windowBackgroundColor)
                WorkspaceTransitionView(workspaceNumber: snapshot.workspaceNumber)
            } else {
                switch snapshot.phase {
            case .choosingWindow:
                Color(nsColor: .windowBackgroundColor)
                WindowHintsView(
                    windows: snapshot.windows,
                    minimizedWindowGroups: snapshot.minimizedWindowGroups,
                    selectedMinimizedGroupID: snapshot.selectedMinimizedGroupID,
                    typedHandle: snapshot.typedHandle,
                    selectingMinimizedWindow: snapshot.selectingMinimizedWindow,
                    minimizedSelectionEnabled: snapshot.windowPickerAction == .arrange,
                    removingWindows: snapshot.removingWindows,
                    assignments: snapshot.assignments,
                    rowCount: snapshot.rowCharacters.count,
                    columnCount: snapshot.columnCharacters.count
                )
            case .choosingCell:
                if let selectedWindow = snapshot.selectedWindow,
                   selectedWindow.frame.intersection(snapshot.screenFrame).area > 0 {
                    DualGridPickerView(
                        pendingRow: snapshot.pendingRow,
                        pendingColumn: snapshot.pendingColumn,
                        startCell: snapshot.startCell,
                        quarterRows: snapshot.rowCharacters,
                        quarterColumns: snapshot.columnCharacters,
                        thirdRows: snapshot.thirdRowCharacters,
                        thirdColumns: snapshot.thirdColumnCharacters,
                        rowDivisionCount: snapshot.rowDivisionCount,
                        columnDivisionCount: snapshot.columnDivisionCount,
                        occupiedFrames: snapshot.conflictOccupiedFrames,
                        currentConflictFrame: snapshot.currentConflictFrame,
                        potentialConflictFrames: snapshot.potentialConflictFrames,
                        screenFrame: snapshot.screenFrame
                    )
                }
            }
            }

            if !snapshot.workspaceTransitionPending {
                ModeStatusView(
                phase: snapshot.phase,
                typedHandle: snapshot.typedHandle,
                selectingMinimizedWindow: snapshot.selectingMinimizedWindow,
                selectedWindowTitle: snapshot.selectedWindow?.title,
                pendingRow: snapshot.pendingRow,
                pendingColumn: snapshot.pendingColumn,
                startCell: snapshot.startCell,
                rows: snapshot.rowCharacters,
                    columns: snapshot.columnCharacters,
                    workspaceNumber: snapshot.workspaceNumber,
                    windowPickerAction: snapshot.windowPickerAction,
                    conflictQueueCount: snapshot.conflictQueueCount,
                    conflictQueueTotal: snapshot.conflictQueueTotal
                )
            }
        }
    }
}

private struct WorkspaceTransitionView: View {
    let workspaceNumber: Int?

    var body: some View {
        VStack(spacing: 14) {
            ProgressView()
                .controlSize(.large)
            Text(workspaceNumber.map { "Switching to workspace \($0)…" } ?? "Switching workspace…")
                .font(.headline)
        }
        .foregroundStyle(.secondary)
    }
}

private struct WindowHintsView: View {
    let windows: [WindowTarget]
    let minimizedWindowGroups: [MinimizedWindowGroup]
    let selectedMinimizedGroupID: String?
    let typedHandle: String
    let selectingMinimizedWindow: Bool
    let minimizedSelectionEnabled: Bool
    let removingWindows: [CGWindowID: WindowPickerAction]

    init(
        windows: [WindowTarget],
        minimizedWindowGroups: [MinimizedWindowGroup],
        selectedMinimizedGroupID: String?,
        typedHandle: String,
        selectingMinimizedWindow: Bool,
        minimizedSelectionEnabled: Bool,
        removingWindows: [CGWindowID: WindowPickerAction],
        assignments: [CGWindowID: GridAssignment],
        rowCount: Int,
        columnCount: Int
    ) {
        self.windows = windows
        self.minimizedWindowGroups = minimizedWindowGroups
        self.selectedMinimizedGroupID = selectedMinimizedGroupID
        self.typedHandle = typedHandle
        self.selectingMinimizedWindow = selectingMinimizedWindow
        self.minimizedSelectionEnabled = minimizedSelectionEnabled
        self.removingWindows = removingWindows
    }

    var body: some View {
        VStack(spacing: 0) {
            MissionControlWindowPicker(
                windows: windows,
                typedHandle: typedHandle,
                acceptsTypedHandle: !selectingMinimizedWindow,
                removingWindows: removingWindows
            )
            .opacity(selectingMinimizedWindow ? 0.22 : 1)
            .animation(.easeOut(duration: 0.14), value: selectingMinimizedWindow)
            if !minimizedWindowGroups.isEmpty {
                MinimizedWindowShelf(
                    groups: minimizedWindowGroups,
                    selectedGroupID: selectedMinimizedGroupID,
                    typedHandle: typedHandle,
                    acceptsTypedHandle: selectingMinimizedWindow,
                    isActive: selectingMinimizedWindow,
                    isEnabled: minimizedSelectionEnabled
                )
                .frame(height: 76)
            }
        }
    }
}

private struct WindowOverviewPlacement: Identifiable {
    let window: WindowTarget
    let frame: CGRect

    var id: CGWindowID { window.id }
}

private struct MissionControlWindowPicker: View {
    let windows: [WindowTarget]
    let typedHandle: String
    let acceptsTypedHandle: Bool
    let removingWindows: [CGWindowID: WindowPickerAction]

    var body: some View {
        GeometryReader { geometry in
            let availableFrame = CGRect(
                x: 48,
                y: 64,
                width: max(1, geometry.size.width - 96),
                height: max(1, geometry.size.height - 112)
            )
            let placements = Self.placements(for: windows, in: availableFrame)

            ForEach(placements) { placement in
                let window = placement.window
                AnimatedWindowThumbnailCard(
                    title: window.title,
                    handle: window.handle,
                    thumbnail: window.thumbnail,
                    typedCount: acceptsTypedHandle ? typedHandle.count : 0,
                    matches: !acceptsTypedHandle || typedHandle.isEmpty || window.handle.hasPrefix(typedHandle),
                    showsHandle: true,
                    removalAction: removingWindows[window.id]
                )
                .frame(width: placement.frame.width, height: placement.frame.height)
                .position(x: placement.frame.midX, y: placement.frame.midY)
            }
        }
    }

    fileprivate static func placements(
        for windows: [WindowTarget],
        in availableFrame: CGRect
    ) -> [WindowOverviewPlacement] {
        guard !windows.isEmpty else { return [] }

        let columnCount = bestColumnCount(for: windows, in: availableFrame)
        let rowCount = Int(ceil(Double(windows.count) / Double(columnCount)))
        let cellWidth = availableFrame.width / CGFloat(columnCount)
        let cellHeight = availableFrame.height / CGFloat(rowCount)

        return windows.enumerated().map { index, window in
            let row = index / columnCount
            let column = index % columnCount
            let windowsInRow = min(columnCount, windows.count - row * columnCount)
            let rowOriginX = availableFrame.midX
                - CGFloat(windowsInRow) * cellWidth / 2
            let cellFrame = CGRect(
                x: rowOriginX + CGFloat(column) * cellWidth + 12,
                y: availableFrame.minY + CGFloat(row) * cellHeight + 12,
                width: max(44, cellWidth - 24),
                height: max(44, cellHeight - 24)
            )
            return WindowOverviewPlacement(
                window: window,
                frame: aspectFit(window.frame.size, in: cellFrame)
            )
        }
    }

    private static func bestColumnCount(
        for windows: [WindowTarget],
        in frame: CGRect
    ) -> Int {
        let maximum = min(windows.count, 6)
        return (1...maximum).max { left, right in
            layoutScore(columns: left, windows: windows, frame: frame)
                < layoutScore(columns: right, windows: windows, frame: frame)
        } ?? 1
    }

    private static func layoutScore(
        columns: Int,
        windows: [WindowTarget],
        frame: CGRect
    ) -> CGFloat {
        let rows = Int(ceil(Double(windows.count) / Double(columns)))
        let maximumSize = CGSize(
            width: max(1, frame.width / CGFloat(columns) - 24),
            height: max(1, frame.height / CGFloat(rows) - 24)
        )
        return windows.reduce(0) { score, window in
            let fitted = aspectFit(window.frame.size, in: CGRect(origin: .zero, size: maximumSize))
            return score + fitted.width * fitted.height
        }
    }

    private static func aspectFit(_ size: CGSize, in frame: CGRect) -> CGRect {
        let safeWidth = max(size.width, 1)
        let safeHeight = max(size.height, 1)
        let scale = min(frame.width / safeWidth, frame.height / safeHeight)
        let fittedSize = CGSize(width: safeWidth * scale, height: safeHeight * scale)
        return CGRect(
            x: frame.midX - fittedSize.width / 2,
            y: frame.midY - fittedSize.height / 2,
            width: fittedSize.width,
            height: fittedSize.height
        )
    }
}

private struct MinimizedWindowShelf: View {
    let groups: [MinimizedWindowGroup]
    let selectedGroupID: String?
    let typedHandle: String
    let acceptsTypedHandle: Bool
    let isActive: Bool
    let isEnabled: Bool

    var body: some View {
        ScrollView(.horizontal) {
            HStack(spacing: 8) {
                if let group = groups.first(where: { $0.id == selectedGroupID }) {
                    ForEach(group.windows) { window in
                        MinimizedWindowCard(
                            window: window,
                            prefix: "N\(group.handle)",
                            typedCount: acceptsTypedHandle ? typedHandle.count : 0,
                            matches: isEnabled && (typedHandle.isEmpty
                                || window.handle.hasPrefix(typedHandle))
                        )
                    }
                } else {
                    ForEach(groups) { group in
                        MinimizedApplicationCard(
                            group: group,
                            prefixSelected: isActive,
                            typedCount: acceptsTypedHandle ? typedHandle.count : 0,
                            matches: isEnabled && (!acceptsTypedHandle
                                || typedHandle.isEmpty
                                || group.handle.hasPrefix(typedHandle))
                        )
                    }
                }
            }
            .padding(.horizontal, 2)
        }
        .scrollIndicators(.hidden)
        .padding(.horizontal, 30)
        .padding(.vertical, 4)
        .background {
            Rectangle()
                .fill(.ultraThinMaterial)
                .overlay(Color.cyan.opacity(isActive ? 0.10 : 0))
        }
        .overlay {
            Rectangle()
                .stroke(isActive ? Color.cyan : Color.clear, lineWidth: 3)
        }
        .overlay(alignment: .top) { Divider() }
        .opacity(isEnabled ? 1 : 0.32)
        .animation(.easeOut(duration: 0.14), value: isActive)
    }
}

private struct MinimizedApplicationCard: View {
    let group: MinimizedWindowGroup
    let prefixSelected: Bool
    let typedCount: Int
    let matches: Bool

    var body: some View {
        ZStack(alignment: .bottomTrailing) {
            if group.windows.count > 1 {
                RoundedRectangle(cornerRadius: 10)
                    .fill(.secondary.opacity(0.25))
                    .frame(width: 44, height: 44)
                    .offset(x: -5, y: -4)
            }
            Group {
                if let icon = group.icon {
                    Image(nsImage: icon).resizable().interpolation(.high)
                } else {
                    Image(systemName: "app.dashed").resizable().scaledToFit()
                }
            }
            .frame(width: 44, height: 44)
            PrefixHintBadge(
                prefix: "N",
                handle: group.handle,
                prefixSelected: prefixSelected,
                typedCount: typedCount,
                matches: matches
            )
            .scaleEffect(0.72, anchor: .bottomTrailing)
            .offset(x: 7, y: 5)
        }
        .frame(width: 50, height: 64)
        .compositingGroup()
        .opacity(matches ? 1 : 0.18)
    }
}

private struct MinimizedWindowCard: View {
    let window: MinimizedWindowTarget
    let prefix: String
    let typedCount: Int
    let matches: Bool

    var body: some View {
        VStack(spacing: 4) {
            Group {
                if !window.title.isEmpty {
                    Text(window.title)
                        .font(.caption.weight(.medium))
                        .lineLimit(1)
                        .frame(maxWidth: 92)
                } else {
                    Color.clear
                        .frame(width: 0)
                }
            }
            .frame(height: 16)

            ZStack(alignment: .bottomTrailing) {
                Group {
                    if let icon = window.icon {
                        Image(nsImage: icon)
                            .resizable()
                            .interpolation(.high)
                    } else {
                        Image(systemName: "app.dashed")
                            .resizable()
                            .scaledToFit()
                            .foregroundStyle(.secondary)
                    }
                }
                .frame(width: 44, height: 44)

                PrefixHintBadge(
                    prefix: prefix,
                    handle: window.handle,
                    prefixSelected: true,
                    typedCount: typedCount,
                    matches: matches
                )
                .scaleEffect(0.72, anchor: .bottomTrailing)
                .offset(x: 7, y: 5)
            }
            .frame(width: 50, height: 48)
        }
        .compositingGroup()
        .opacity(matches ? 1 : 0.18)
    }

}

private struct PrefixHintBadge: View {
    let prefix: String
    let handle: String
    let prefixSelected: Bool
    let typedCount: Int
    let matches: Bool

    var body: some View {
        HStack(spacing: 2) {
            Text(prefix)
                .foregroundStyle(Color.black.opacity(prefixSelected ? 0.22 : 0.65))
            let characters = Array(handle)
            ForEach(characters.indices, id: \.self) { index in
                Text(String(characters[index]))
                    .foregroundStyle(
                        Color.black.opacity(index < typedCount ? 0.22 : 1)
                    )
            }
        }
        .font(.headline.bold().monospaced())
        .padding(.horizontal, 8)
        .padding(.vertical, 5)
        .background(matches ? Color.cyan : Color.gray, in: RoundedRectangle(cornerRadius: 7))
    }
}

private struct WindowHandlePlacement: Identifiable {
    let id: CGWindowID
    let handle: String
    let typedCount: Int
    let matches: Bool
    let position: CGPoint
}

private struct WindowHandleLayer: View {
    let placements: [WindowHandlePlacement]

    init(
        windows: [WindowTarget],
        assignments: [CGWindowID: GridAssignment],
        gridFrame: CGRect,
        typedHandle: String
    ) {
        var occupiedFrames: [CGRect] = []
        placements = windows.compactMap { window in
            guard let assignment = assignments[window.id] else {
                return nil
            }

            let windowFrame = assignment.frame(in: gridFrame)
            let overlapIndex = occupiedFrames.filter {
                !$0.intersection(windowFrame).isNull
            }.count
            occupiedFrames.append(windowFrame)

            let row = overlapIndex % 4
            let column = overlapIndex / 4
            let position = CGPoint(
                x: min(windowFrame.maxX - 28, windowFrame.minX + 34 + CGFloat(column) * 72),
                y: min(windowFrame.maxY - 22, windowFrame.minY + 24 + CGFloat(row) * 46)
            )
            return WindowHandlePlacement(
                id: window.id,
                handle: window.handle,
                typedCount: typedHandle.count,
                matches: typedHandle.isEmpty || window.handle.hasPrefix(typedHandle),
                position: position
            )
        }
    }

    var body: some View {
        ForEach(placements) { placement in
            HintBadge(
                handle: placement.handle,
                typedCount: placement.typedCount,
                matches: placement.matches
            )
            .position(placement.position)
        }
    }
}

private struct CommandCenterGrid: View {
    let frame: CGRect
    let rowCount: Int
    let columnCount: Int

    var body: some View {
        Canvas { context, _ in
            let path = Path { path in
                path.addRect(frame)
            }
            context.fill(path, with: .color(.black.opacity(0.12)))
            context.stroke(path, with: .color(.white.opacity(0.4)), lineWidth: 1)

            for index in 1..<columnCount {
                let x = frame.minX + frame.width * CGFloat(index) / CGFloat(columnCount)
                context.stroke(
                    Path { path in
                        path.move(to: CGPoint(x: x, y: frame.minY))
                        path.addLine(to: CGPoint(x: x, y: frame.maxY))
                    },
                    with: .color(.white.opacity(0.2)),
                    lineWidth: 1
                )
            }
            for index in 1..<rowCount {
                let y = frame.minY + frame.height * CGFloat(index) / CGFloat(rowCount)
                context.stroke(
                    Path { path in
                        path.move(to: CGPoint(x: frame.minX, y: y))
                        path.addLine(to: CGPoint(x: frame.maxX, y: y))
                    },
                    with: .color(.white.opacity(0.2)),
                    lineWidth: 1
                )
            }
        }
    }
}

private extension GridAssignment {
    func frame(in gridFrame: CGRect) -> CGRect {
        let cellWidth = gridFrame.width / CGFloat(resolvedColumnCount)
        let cellHeight = gridFrame.height / CGFloat(resolvedRowCount)
        return CGRect(
            x: gridFrame.minX + CGFloat(firstColumn) * cellWidth,
            y: gridFrame.minY + CGFloat(firstRow) * cellHeight,
            width: CGFloat(lastColumn - firstColumn + 1) * cellWidth,
            height: CGFloat(lastRow - firstRow + 1) * cellHeight
        )
    }
}

private struct UntiledWindowStrip: View {
    let windows: [WindowTarget]
    let typedHandle: String

    var body: some View {
        if !windows.isEmpty {
            VStack(alignment: .leading, spacing: 8) {
                Text("Untiled")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)

                ScrollView(.horizontal) {
                    HStack(spacing: 18) {
                        ForEach(windows) { window in
                            let matches = typedHandle.isEmpty
                                || window.handle.hasPrefix(typedHandle)
                            WindowThumbnailCard(
                                title: window.title,
                                handle: window.handle,
                                thumbnail: window.thumbnail,
                                typedCount: typedHandle.count,
                                matches: matches,
                                showsHandle: true
                            )
                            .frame(width: 210, height: 125)
                        }
                    }
                }
                .scrollIndicators(.hidden)
            }
            .padding(.horizontal, 48)
            .padding(.vertical, 10)
            .background(.ultraThinMaterial)
        }
    }
}

private struct WindowThumbnailCard: View {
    let title: String
    let handle: String
    let thumbnail: CGImage?
    let typedCount: Int
    let matches: Bool
    let showsHandle: Bool

    var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 12)
                .fill(.black.opacity(0.22))

            if let thumbnail {
                Image(decorative: thumbnail, scale: 1)
                    .resizable()
                    .interpolation(.high)
                    .antialiased(true)
                    .scaledToFit()
                    .clipShape(RoundedRectangle(cornerRadius: 9))
                    .padding(5)
            } else {
                Image(systemName: "macwindow")
                    .font(.largeTitle)
                    .foregroundStyle(.secondary)
            }

            if showsHandle {
                HintBadge(
                    handle: handle,
                    typedCount: typedCount,
                    matches: matches
                )
            }

            VStack {
                Spacer()
                Text(title.isEmpty ? "Untitled Window" : title)
                    .font(.caption)
                    .lineLimit(1)
                    .foregroundStyle(.white)
                    .padding(.horizontal, 9)
                    .padding(.vertical, 5)
                    .background(.black.opacity(0.72), in: Capsule())
                    .padding(10)
            }
        }
        .overlay {
            RoundedRectangle(cornerRadius: 12)
                .stroke(matches ? Color.accentColor : Color.clear, lineWidth: 3)
        }
        .shadow(color: .black.opacity(0.35), radius: 12, y: 5)
        .opacity(matches ? 1 : 0.14)
    }
}

private struct AnimatedWindowThumbnailCard: View {
    let title: String
    let handle: String
    let thumbnail: CGImage?
    let typedCount: Int
    let matches: Bool
    let showsHandle: Bool
    let removalAction: WindowPickerAction?

    @State private var isRemoving = false

    var body: some View {
        WindowThumbnailCard(
            title: title,
            handle: handle,
            thumbnail: thumbnail,
            typedCount: typedCount,
            matches: matches,
            showsHandle: showsHandle
        )
        .scaleEffect(removalScale)
        .opacity(isRemoving ? 0 : 1)
        .offset(y: removalAction == .minimize && isRemoving ? 24 : 0)
        .onAppear {
            guard removalAction != nil else { return }
            withAnimation(.easeInOut(duration: 0.24)) {
                isRemoving = true
            }
        }
    }

    private var removalScale: CGFloat {
        guard isRemoving else { return 1 }
        return removalAction == .minimize ? 0.2 : 0.88
    }
}

private struct HintBadge: View {
    let handle: String
    let typedCount: Int
    let matches: Bool

    var body: some View {
        HStack(spacing: 0) {
            let characters = Array(handle)
            ForEach(characters.indices, id: \.self) { index in
                Text(String(characters[index]))
                    .foregroundStyle(
                        Color.black.opacity(index < typedCount ? 0.22 : 1)
                    )
            }
        }
        .font(.title2.bold().monospaced())
        .padding(.horizontal, 10)
        .padding(.vertical, 5)
        .background(
            indexColor,
            in: RoundedRectangle(cornerRadius: 7)
        )
        .overlay {
            RoundedRectangle(cornerRadius: 7)
                .stroke(.black.opacity(0.65), lineWidth: 1)
        }
        .shadow(radius: 3)
        .opacity(matches ? 1 : 0.16)
    }

    private var indexColor: Color {
        matches ? .yellow : .gray
    }
}

private struct GridKey: Identifiable {
    let divisionCount: Int
    let index: Int
    let character: Character

    var id: String { "\(divisionCount)-\(index)" }
}

private struct DualGridPickerView: View {
    let pendingRow: Int?
    let pendingColumn: Int?
    let startCell: GridCell?
    let quarterRows: [Character]
    let quarterColumns: [Character]
    let thirdRows: [Character]
    let thirdColumns: [Character]
    let rowDivisionCount: Int?
    let columnDivisionCount: Int?
    let occupiedFrames: [CGRect]
    let currentConflictFrame: CGRect?
    let potentialConflictFrames: [CGRect]
    let screenFrame: CGRect

    var body: some View {
        GeometryReader { geometry in
            GridGuideCanvas(
                size: geometry.size,
                pendingRow: pendingRow,
                pendingColumn: pendingColumn,
                startCell: startCell,
                rowDivisionCount: rowDivisionCount,
                columnDivisionCount: columnDivisionCount,
                occupiedFrames: occupiedFrames,
                currentConflictFrame: currentConflictFrame,
                potentialConflictFrames: potentialConflictFrames,
                screenFrame: screenFrame
            )
            OverlappingGridCellLabels(
                size: geometry.size,
                quarterRows: quarterRows,
                quarterColumns: quarterColumns,
                thirdRows: thirdRows,
                thirdColumns: thirdColumns,
                rowDivisionCount: rowDivisionCount,
                columnDivisionCount: columnDivisionCount,
                validCoordinateIDs: validCoordinateIDs,
                warningCoordinateIDs: warningCoordinateIDs
            )
        }
    }

    private var validCoordinateIDs: Set<String> {
        guard !occupiedFrames.isEmpty else { return [] }
        var result: Set<String> = ["__filtering__"]
        for rows in 3...4 where rowDivisionCount == nil || rowDivisionCount == rows {
            for columns in 3...4 where columnDivisionCount == nil || columnDivisionCount == columns {
                for row in 0..<rows {
                    for column in 0..<columns where isValid(
                        row: row, column: column, rows: rows, columns: columns
                    ) {
                        result.insert("\(rows)x\(columns)-\(row)-\(column)")
                    }
                }
            }
        }
        return result
    }

    private var warningCoordinateIDs: Set<String> {
        var result = Set<String>()
        for rows in 3...4 where rowDivisionCount == nil || rowDivisionCount == rows {
            for columns in 3...4 where columnDivisionCount == nil || columnDivisionCount == columns {
                for row in 0..<rows {
                    for column in 0..<columns where overlapsPotentialConflict(
                        row: row, column: column, rows: rows, columns: columns
                    ) {
                        result.insert("\(rows)x\(columns)-\(row)-\(column)")
                    }
                }
            }
        }
        return result
    }

    private func isValid(row: Int, column: Int, rows: Int, columns: Int) -> Bool {
        !occupiedFrames.contains {
            $0.intersection(candidateFrame(row: row, column: column, rows: rows, columns: columns)).area > 1
        }
    }

    private func overlapsPotentialConflict(
        row: Int, column: Int, rows: Int, columns: Int
    ) -> Bool {
        potentialConflictFrames.contains {
            $0.intersection(candidateFrame(row: row, column: column, rows: rows, columns: columns)).area > 1
        }
    }

    private func candidateFrame(row: Int, column: Int, rows: Int, columns: Int) -> CGRect {
        let firstRow = startCell.map { min($0.row, row) } ?? row
        let lastRow = startCell.map { max($0.row, row) } ?? row
        let firstColumn = startCell.map { min($0.column, column) } ?? column
        let lastColumn = startCell.map { max($0.column, column) } ?? column
        let width = screenFrame.width / CGFloat(columns)
        let height = screenFrame.height / CGFloat(rows)
        let frame = CGRect(
            x: screenFrame.minX + CGFloat(firstColumn) * width,
            y: screenFrame.maxY - CGFloat(lastRow + 1) * height,
            width: CGFloat(lastColumn - firstColumn + 1) * width,
            height: CGFloat(lastRow - firstRow + 1) * height
        )
        return frame
    }
}

private struct OverlappingGridCellLabels: View {
    let size: CGSize
    let quarterRows: [Character]
    let quarterColumns: [Character]
    let thirdRows: [Character]
    let thirdColumns: [Character]
    let rowDivisionCount: Int?
    let columnDivisionCount: Int?
    let validCoordinateIDs: Set<String>
    let warningCoordinateIDs: Set<String>

    var body: some View {
        if isCompatible(rows: 3, columns: 3) {
            GridFamilyCellLabels(
                size: size,
                rows: thirdRows,
                columns: thirdColumns,
                divisionCount: 3,
                anchorDirection: -1,
                rowDivisionCount: rowDivisionCount,
                columnDivisionCount: columnDivisionCount,
                validCoordinateIDs: validCoordinateIDs,
                warningCoordinateIDs: warningCoordinateIDs
            )
        }
        if isCompatible(rows: 4, columns: 4) {
            GridFamilyCellLabels(
                size: size,
                rows: quarterRows,
                columns: quarterColumns,
                divisionCount: 4,
                anchorDirection: 1,
                rowDivisionCount: rowDivisionCount,
                columnDivisionCount: columnDivisionCount,
                validCoordinateIDs: validCoordinateIDs,
                warningCoordinateIDs: warningCoordinateIDs
            )
        }
        if isCompatible(rows: 4, columns: 3) {
            MixedGridIntersectionLabels(
                size: size,
                rows: quarterRows,
                columns: thirdColumns,
                rowCount: 4,
                columnCount: 3,
                rowColor: .orange,
                columnColor: .cyan,
                offset: CGSize(width: -5, height: 5),
                rowDivisionCount: rowDivisionCount,
                columnDivisionCount: columnDivisionCount,
                validCoordinateIDs: validCoordinateIDs,
                warningCoordinateIDs: warningCoordinateIDs
            )
        }
        if isCompatible(rows: 3, columns: 4) {
            MixedGridIntersectionLabels(
                size: size,
                rows: thirdRows,
                columns: quarterColumns,
                rowCount: 3,
                columnCount: 4,
                rowColor: .cyan,
                columnColor: .orange,
                offset: CGSize(width: 5, height: -5),
                rowDivisionCount: rowDivisionCount,
                columnDivisionCount: columnDivisionCount,
                validCoordinateIDs: validCoordinateIDs,
                warningCoordinateIDs: warningCoordinateIDs
            )
        }
    }

    private func isCompatible(rows: Int, columns: Int) -> Bool {
        (rowDivisionCount == nil || rowDivisionCount == rows)
            && (columnDivisionCount == nil || columnDivisionCount == columns)
    }
}

private struct MixedGridIntersectionLabels: View {
    let size: CGSize
    let rows: [Character]
    let columns: [Character]
    let rowCount: Int
    let columnCount: Int
    let rowColor: Color
    let columnColor: Color
    let offset: CGSize
    let rowDivisionCount: Int?
    let columnDivisionCount: Int?
    let validCoordinateIDs: Set<String>
    let warningCoordinateIDs: Set<String>

    var body: some View {
        let cellWidth = size.width / CGFloat(columnCount)
        let cellHeight = size.height / CGFloat(rowCount)

        ForEach(intersections) { intersection in
            MixedGridIntersectionBlock(
                rows: rows,
                columns: columns,
                intersectionRow: intersection.row,
                intersectionColumn: intersection.column,
                rowColor: rowColor,
                columnColor: columnColor,
                rowIsActive: rowDivisionCount == nil || rowDivisionCount == rowCount,
                columnIsActive: columnDivisionCount == nil || columnDivisionCount == columnCount,
                validCoordinateIDs: validCoordinateIDs,
                warningCoordinateIDs: warningCoordinateIDs
            )
            .position(
                x: CGFloat(intersection.column) * cellWidth + offset.width,
                y: CGFloat(intersection.row) * cellHeight + offset.height
            )
        }
    }

    private var intersections: [GridCellKey] {
        (1..<rowCount).flatMap { row in
            (1..<columnCount).map { column in
                GridCellKey(row: row, column: column, label: "")
            }
        }.filter(isVisible)
    }

    private func isVisible(_ intersection: GridCellKey) -> Bool {
        guard !validCoordinateIDs.isEmpty else { return true }
        for row in (intersection.row - 1)...intersection.row {
            for column in (intersection.column - 1)...intersection.column {
                if validCoordinateIDs.contains("\(rowCount)x\(columnCount)-\(row)-\(column)") {
                    return true
                }
            }
        }
        return false
    }
}

private struct MixedGridIntersectionBlock: View {
    let rows: [Character]
    let columns: [Character]
    let intersectionRow: Int
    let intersectionColumn: Int
    let rowColor: Color
    let columnColor: Color
    let rowIsActive: Bool
    let columnIsActive: Bool
    let validCoordinateIDs: Set<String>
    let warningCoordinateIDs: Set<String>

    var body: some View {
        VStack(spacing: 1) {
            HStack(spacing: 1) {
                coordinate(row: intersectionRow - 1, column: intersectionColumn - 1)
                coordinate(row: intersectionRow - 1, column: intersectionColumn)
            }
            HStack(spacing: 1) {
                coordinate(row: intersectionRow, column: intersectionColumn - 1)
                coordinate(row: intersectionRow, column: intersectionColumn)
            }
        }
        .padding(2)
        .background(.black.opacity(0.88), in: RoundedRectangle(cornerRadius: 6))
        .overlay {
            RoundedRectangle(cornerRadius: 6)
                .stroke(
                    LinearGradient(
                        colors: [columnColor, rowColor],
                        startPoint: .leading,
                        endPoint: .trailing
                    ),
                    lineWidth: 2
                )
        }
        .shadow(color: .black.opacity(0.35), radius: 3)
    }

    private func coordinate(row: Int, column: Int) -> some View {
        HStack(spacing: 0) {
            Text(String(columns[column]))
                .foregroundStyle(columnColor)
                .opacity(columnIsActive ? 1 : 0.12)
            Text(String(rows[row]))
                .foregroundStyle(rowColor)
                .opacity(rowIsActive ? 1 : 0.12)
        }
        .font(.caption2.bold().monospaced())
        .frame(width: 27, height: 21)
        .background(.white.opacity(0.06), in: RoundedRectangle(cornerRadius: 3))
        .background(
            isWarning(row: row, column: column) ? Color.red.opacity(0.18) : .clear,
            in: RoundedRectangle(cornerRadius: 3)
        )
        .opacity(validCoordinateIDs.isEmpty || validCoordinateIDs.contains(
            "\(rows.count)x\(columns.count)-\(row)-\(column)"
        ) ? (isWarning(row: row, column: column) ? 0.48 : 1) : 0)
    }

    private func isWarning(row: Int, column: Int) -> Bool {
        warningCoordinateIDs.contains("\(rows.count)x\(columns.count)-\(row)-\(column)")
    }
}

private struct GridFamilyCellLabels: View {
    let size: CGSize
    let rows: [Character]
    let columns: [Character]
    let divisionCount: Int
    let anchorDirection: CGFloat
    let rowDivisionCount: Int?
    let columnDivisionCount: Int?
    let validCoordinateIDs: Set<String>
    let warningCoordinateIDs: Set<String>

    var body: some View {
        let cellWidth = size.width / CGFloat(divisionCount)
        let cellHeight = size.height / CGFloat(divisionCount)

        ForEach(intersections) { intersection in
            GridIntersectionLabelBlock(
                rows: rows,
                columns: columns,
                intersectionRow: intersection.row,
                intersectionColumn: intersection.column,
                divisionCount: divisionCount,
                rowIsActive: rowDivisionCount == nil || rowDivisionCount == divisionCount,
                columnIsActive: columnDivisionCount == nil || columnDivisionCount == divisionCount,
                validCoordinateIDs: validCoordinateIDs,
                warningCoordinateIDs: warningCoordinateIDs
            )
            .position(
                x: CGFloat(intersection.column) * cellWidth + sharedPointOffset,
                y: CGFloat(intersection.row) * cellHeight + sharedPointOffset
            )
        }
    }

    private var intersections: [GridCellKey] {
        (1..<divisionCount).flatMap { row in
            (1..<divisionCount).map { column in
                GridCellKey(row: row, column: column, label: "")
            }
        }.filter(isVisible)
    }

    private func isVisible(_ intersection: GridCellKey) -> Bool {
        guard !validCoordinateIDs.isEmpty else { return true }
        for row in (intersection.row - 1)...intersection.row {
            for column in (intersection.column - 1)...intersection.column {
                if validCoordinateIDs.contains("\(divisionCount)x\(divisionCount)-\(row)-\(column)") {
                    return true
                }
            }
        }
        return false
    }

    private var sharedPointOffset: CGFloat {
        divisionCount == 4 ? 4 : -4
    }
}

private struct GridIntersectionLabelBlock: View {
    let rows: [Character]
    let columns: [Character]
    let intersectionRow: Int
    let intersectionColumn: Int
    let divisionCount: Int
    let rowIsActive: Bool
    let columnIsActive: Bool
    let validCoordinateIDs: Set<String>
    let warningCoordinateIDs: Set<String>

    var body: some View {
        VStack(spacing: 1) {
            HStack(spacing: 1) {
                coordinate(row: intersectionRow - 1, column: intersectionColumn - 1)
                coordinate(row: intersectionRow - 1, column: intersectionColumn)
            }
            HStack(spacing: 1) {
                coordinate(row: intersectionRow, column: intersectionColumn - 1)
                coordinate(row: intersectionRow, column: intersectionColumn)
            }
        }
        .padding(3)
        .background(.black.opacity(0.86), in: RoundedRectangle(cornerRadius: 7))
        .overlay {
            RoundedRectangle(cornerRadius: 7)
                .stroke(divisionCount == 3 ? Color.cyan : Color.orange, lineWidth: 2)
        }
        .shadow(color: .black.opacity(0.35), radius: 3)
    }

    private func coordinate(row: Int, column: Int) -> some View {
        HStack(spacing: 0) {
            Text(String(columns[column]))
                .opacity(columnIsActive ? 1 : 0.14)
            Text(String(rows[row]))
                .opacity(rowIsActive ? 1 : 0.14)
        }
        .font(.caption.bold().monospaced())
        .foregroundStyle(divisionCount == 3 ? Color.cyan : Color.orange)
        .frame(width: 30, height: 24)
        .background(
            (divisionCount == 3 ? Color.cyan : Color.orange).opacity(0.12),
            in: RoundedRectangle(cornerRadius: 3)
        )
        .background(
            isWarning(row: row, column: column) ? Color.red.opacity(0.18) : .clear,
            in: RoundedRectangle(cornerRadius: 3)
        )
        .opacity(validCoordinateIDs.isEmpty || validCoordinateIDs.contains(
            "\(divisionCount)x\(divisionCount)-\(row)-\(column)"
        ) ? (isWarning(row: row, column: column) ? 0.48 : 1) : 0)
    }

    private func isWarning(row: Int, column: Int) -> Bool {
        warningCoordinateIDs.contains("\(divisionCount)x\(divisionCount)-\(row)-\(column)")
    }
}

private struct GridCellKey: Identifiable {
    let row: Int
    let column: Int
    let label: String

    var id: String { "\(row)-\(column)" }
}

private struct ResolvedGridCellLabels: View {
    let size: CGSize
    let rows: [Character]
    let columns: [Character]

    var body: some View {
        ForEach(cellKeys) { key in
            Text(key.label)
                .font(.title.bold().monospaced())
                .foregroundStyle(.white)
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
                .background(.black.opacity(0.78), in: RoundedRectangle(cornerRadius: 8))
                .overlay {
                    RoundedRectangle(cornerRadius: 8)
                        .stroke(.white, lineWidth: 1)
                }
                .position(
                    x: (CGFloat(key.column) + 0.5) * size.width / CGFloat(columns.count),
                    y: (CGFloat(key.row) + 0.5) * size.height / CGFloat(rows.count)
                )
        }
    }

    private var cellKeys: [GridCellKey] {
        rows.enumerated().flatMap { row, rowCharacter in
            columns.enumerated().map { column, columnCharacter in
                GridCellKey(
                    row: row,
                    column: column,
                    label: "\(columnCharacter)\(rowCharacter)"
                )
            }
        }
    }
}

private struct ProjectedAxisKeyLabels: View {
    let size: CGSize
    let pendingRow: Int?
    let pendingColumn: Int?
    let quarterRows: [Character]
    let quarterColumns: [Character]
    let thirdRows: [Character]
    let thirdColumns: [Character]
    let rowDivisionCount: Int?
    let columnDivisionCount: Int?

    var body: some View {
        if let pendingColumn, let columnDivisionCount, rowDivisionCount == nil {
            let centerX = (CGFloat(pendingColumn) + 0.5) * size.width / CGFloat(columnDivisionCount)
            ProjectedVerticalKeyTrack(
                size: size,
                centerX: centerX,
                thirdKeys: thirdRows,
                quarterKeys: quarterRows
            )
        } else if let pendingRow, let rowDivisionCount, columnDivisionCount == nil {
            let centerY = (CGFloat(pendingRow) + 0.5) * size.height / CGFloat(rowDivisionCount)
            ProjectedHorizontalKeyTrack(
                size: size,
                centerY: centerY,
                thirdKeys: thirdColumns,
                quarterKeys: quarterColumns
            )
        }
    }
}

private struct ProjectedVerticalKeyTrack: View {
    let size: CGSize
    let centerX: CGFloat
    let thirdKeys: [Character]
    let quarterKeys: [Character]

    var body: some View {
        ForEach(keys(thirdKeys, divisions: 3)) { key in
            GridAxisKeyBadge(character: key.character, divisionCount: 3)
                .position(
                    x: centerX - 42,
                    y: (CGFloat(key.index) + 0.5) * size.height / 3
                )
        }
        ForEach(keys(quarterKeys, divisions: 4)) { key in
            GridAxisKeyBadge(character: key.character, divisionCount: 4)
                .position(
                    x: centerX + 42,
                    y: (CGFloat(key.index) + 0.5) * size.height / 4
                )
        }
    }

    private func keys(_ characters: [Character], divisions: Int) -> [GridKey] {
        characters.enumerated().map {
            GridKey(divisionCount: divisions, index: $0.offset, character: $0.element)
        }
    }
}

private struct ProjectedHorizontalKeyTrack: View {
    let size: CGSize
    let centerY: CGFloat
    let thirdKeys: [Character]
    let quarterKeys: [Character]

    var body: some View {
        ForEach(keys(thirdKeys, divisions: 3)) { key in
            GridAxisKeyBadge(character: key.character, divisionCount: 3)
                .position(
                    x: (CGFloat(key.index) + 0.5) * size.width / 3,
                    y: centerY - 30
                )
        }
        ForEach(keys(quarterKeys, divisions: 4)) { key in
            GridAxisKeyBadge(character: key.character, divisionCount: 4)
                .position(
                    x: (CGFloat(key.index) + 0.5) * size.width / 4,
                    y: centerY + 30
                )
        }
    }

    private func keys(_ characters: [Character], divisions: Int) -> [GridKey] {
        characters.enumerated().map {
            GridKey(divisionCount: divisions, index: $0.offset, character: $0.element)
        }
    }
}

private struct GridGuideCanvas: View {
    let size: CGSize
    let pendingRow: Int?
    let pendingColumn: Int?
    let startCell: GridCell?
    let rowDivisionCount: Int?
    let columnDivisionCount: Int?
    let occupiedFrames: [CGRect]
    let currentConflictFrame: CGRect?
    let potentialConflictFrames: [CGRect]
    let screenFrame: CGRect

    var body: some View {
        Canvas { context, _ in
            context.fill(Path(CGRect(origin: .zero, size: size)), with: .color(.gray.opacity(0.25)))

            for occupiedFrame in occupiedFrames {
                let clipped = occupiedFrame.intersection(screenFrame)
                guard !clipped.isNull else { continue }
                let localFrame = CGRect(
                    x: clipped.minX - screenFrame.minX,
                    y: screenFrame.maxY - clipped.maxY,
                    width: clipped.width,
                    height: clipped.height
                )
                context.fill(Path(localFrame), with: .color(.black.opacity(0.22)))
            }

            for warningFrame in potentialConflictFrames {
                let clipped = warningFrame.intersection(screenFrame)
                guard !clipped.isNull else { continue }
                let localFrame = CGRect(
                    x: clipped.minX - screenFrame.minX,
                    y: screenFrame.maxY - clipped.maxY,
                    width: clipped.width,
                    height: clipped.height
                )
                context.fill(Path(localFrame), with: .color(.red.opacity(0.10)))
            }

            if let currentConflictFrame {
                let clipped = currentConflictFrame.intersection(screenFrame)
                if !clipped.isNull {
                    let localFrame = CGRect(
                        x: clipped.minX - screenFrame.minX,
                        y: screenFrame.maxY - clipped.maxY,
                        width: clipped.width,
                        height: clipped.height
                    )
                    context.fill(Path(localFrame), with: .color(.red.opacity(0.28)))
                    context.stroke(Path(localFrame), with: .color(.red), lineWidth: 3)
                }
            }

            if columnDivisionCount == nil && rowDivisionCount == nil {
                fillGridCells(in: &context, divisions: 3, color: .cyan.opacity(0.09))
                fillGridCells(in: &context, divisions: 4, color: .orange.opacity(0.09))
            } else {
                if columnDivisionCount == 3 || rowDivisionCount == 3 {
                    fillGridCells(in: &context, divisions: 3, color: .cyan.opacity(0.09))
                }
                if columnDivisionCount == 4 || rowDivisionCount == 4 {
                    fillGridCells(in: &context, divisions: 4, color: .orange.opacity(0.09))
                }
            }

            if let startCell, let rowDivisionCount, let columnDivisionCount {
                context.fill(
                    Path(cellFrame(startCell, rows: rowDivisionCount, columns: columnDivisionCount)),
                    with: .color(.yellow.opacity(0.25))
                )
            }
            if let pendingColumn, let columnDivisionCount {
                let frame = CGRect(
                    x: CGFloat(pendingColumn) * size.width / CGFloat(columnDivisionCount),
                    y: 0,
                    width: size.width / CGFloat(columnDivisionCount),
                    height: size.height
                )
                context.fill(Path(frame), with: .color(.accentColor.opacity(0.14)))
            }
            if let pendingRow, let rowDivisionCount {
                let frame = CGRect(
                    x: 0,
                    y: CGFloat(pendingRow) * size.height / CGFloat(rowDivisionCount),
                    width: size.width,
                    height: size.height / CGFloat(rowDivisionCount)
                )
                context.fill(Path(frame), with: .color(.accentColor.opacity(0.14)))
            }

            if columnDivisionCount == nil || columnDivisionCount == 3 {
                drawVerticalGuides(in: &context, divisions: 3, color: .cyan)
            }
            if columnDivisionCount == nil || columnDivisionCount == 4 {
                drawVerticalGuides(in: &context, divisions: 4, color: .orange)
            }
            if rowDivisionCount == nil || rowDivisionCount == 3 {
                drawHorizontalGuides(in: &context, divisions: 3, color: .cyan)
            }
            if rowDivisionCount == nil || rowDivisionCount == 4 {
                drawHorizontalGuides(in: &context, divisions: 4, color: .orange)
            }
        }
    }

    private func fillGridCells(
        in context: inout GraphicsContext,
        divisions: Int,
        color: Color
    ) {
        let cellWidth = size.width / CGFloat(divisions)
        let cellHeight = size.height / CGFloat(divisions)
        for row in 0..<divisions {
            for column in 0..<divisions where (row + column).isMultiple(of: 2) {
                context.fill(
                    Path(CGRect(
                        x: CGFloat(column) * cellWidth,
                        y: CGFloat(row) * cellHeight,
                        width: cellWidth,
                        height: cellHeight
                    )),
                    with: .color(color)
                )
            }
        }
    }

    private func cellFrame(_ cell: GridCell, rows: Int, columns: Int) -> CGRect {
        CGRect(
            x: CGFloat(cell.column) * size.width / CGFloat(columns),
            y: CGFloat(cell.row) * size.height / CGFloat(rows),
            width: size.width / CGFloat(columns),
            height: size.height / CGFloat(rows)
        )
    }

    private func drawVerticalGuides(
        in context: inout GraphicsContext,
        divisions: Int,
        color: Color
    ) {
        for boundary in 0...divisions {
            let x = CGFloat(boundary) * size.width / CGFloat(divisions)
            var path = Path()
            path.move(to: CGPoint(x: x, y: 0))
            path.addLine(to: CGPoint(x: x, y: size.height))
            context.stroke(path, with: .color(color), lineWidth: divisions == 3 ? 2 : 1)
        }
    }

    private func drawHorizontalGuides(
        in context: inout GraphicsContext,
        divisions: Int,
        color: Color
    ) {
        for boundary in 0...divisions {
            let y = CGFloat(boundary) * size.height / CGFloat(divisions)
            var path = Path()
            path.move(to: CGPoint(x: 0, y: y))
            path.addLine(to: CGPoint(x: size.width, y: y))
            context.stroke(path, with: .color(color), lineWidth: divisions == 3 ? 2 : 1)
        }
    }
}

private struct GridAxisKeyLabels: View {
    let size: CGSize
    let quarterRows: [Character]
    let quarterColumns: [Character]
    let thirdRows: [Character]
    let thirdColumns: [Character]
    let rowDivisionCount: Int?
    let columnDivisionCount: Int?

    var body: some View {
        let columnKeys = keys(thirds: thirdColumns, quarters: quarterColumns, selected: columnDivisionCount)
        let rowKeys = keys(thirds: thirdRows, quarters: quarterRows, selected: rowDivisionCount)

        GridRulerBands(
            size: size,
            rowDivisionCount: rowDivisionCount,
            columnDivisionCount: columnDivisionCount
        )
        ForEach(columnKeys) { key in
            GridAxisKeyBadge(character: key.character, divisionCount: key.divisionCount)
                .position(
                    x: (CGFloat(key.index) + 0.5) * size.width / CGFloat(key.divisionCount),
                    y: columnLabelOffset(for: key.divisionCount)
                )
        }
        ForEach(rowKeys) { key in
            GridAxisKeyBadge(character: key.character, divisionCount: key.divisionCount)
                .position(
                    x: rowLabelOffset(for: key.divisionCount),
                    y: (CGFloat(key.index) + 0.5) * size.height / CGFloat(key.divisionCount)
                )
        }
    }

    private func keys(
        thirds: [Character],
        quarters: [Character],
        selected: Int?
    ) -> [GridKey] {
        var result: [GridKey] = []
        if selected == nil || selected == 3 {
            result += thirds.enumerated().map {
                GridKey(divisionCount: 3, index: $0.offset, character: $0.element)
            }
        }
        if selected == nil || selected == 4 {
            result += quarters.enumerated().map {
                GridKey(divisionCount: 4, index: $0.offset, character: $0.element)
            }
        }
        return result
    }

    private func columnLabelOffset(for divisions: Int) -> CGFloat {
        guard columnDivisionCount == nil else { return size.height - 30 }
        return size.height - (divisions == 3 ? 78 : 26)
    }

    private func rowLabelOffset(for divisions: Int) -> CGFloat {
        guard rowDivisionCount == nil else { return size.width - 30 }
        return size.width - (divisions == 3 ? 78 : 26)
    }
}

private struct GridRulerBands: View {
    let size: CGSize
    let rowDivisionCount: Int?
    let columnDivisionCount: Int?

    var body: some View {
        if columnDivisionCount == nil {
            rulerBand(width: size.width, height: 52, divisionCount: 3)
                .position(x: size.width / 2, y: size.height - 78)
            rulerBand(width: size.width, height: 52, divisionCount: 4)
                .position(x: size.width / 2, y: size.height - 26)
        } else if let columnDivisionCount {
            rulerBand(width: size.width, height: 60, divisionCount: columnDivisionCount)
                .position(x: size.width / 2, y: size.height - 30)
        }

        if rowDivisionCount == nil {
            rulerBand(width: 52, height: size.height, divisionCount: 3)
                .position(x: size.width - 78, y: size.height / 2)
            rulerBand(width: 52, height: size.height, divisionCount: 4)
                .position(x: size.width - 26, y: size.height / 2)
        } else if let rowDivisionCount {
            rulerBand(width: 60, height: size.height, divisionCount: rowDivisionCount)
                .position(x: size.width - 30, y: size.height / 2)
        }
    }

    private func rulerBand(width: CGFloat, height: CGFloat, divisionCount: Int) -> some View {
        Rectangle()
            .fill(.black.opacity(0.64))
            .frame(width: width, height: height)
            .overlay {
                Rectangle()
                    .stroke(divisionCount == 3 ? Color.cyan : Color.white, lineWidth: 2)
            }
    }
}

private struct GridAxisKeyBadge: View {
    let character: Character
    let divisionCount: Int

    var body: some View {
        HStack(spacing: 5) {
            Text(divisionCount == 3 ? "⅓" : "¼")
                .font(.caption.bold())
                .foregroundStyle(divisionCount == 3 ? Color.cyan : Color.white)
            Text(String(character))
        }
            .font(.title2.bold().monospaced())
            .foregroundStyle(.white)
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .background(.black.opacity(0.78), in: RoundedRectangle(cornerRadius: 8))
            .overlay {
                RoundedRectangle(cornerRadius: 8)
                    .stroke(divisionCount == 3 ? Color.cyan : Color.white, lineWidth: 2)
            }
    }
}

private struct ModeStatusView: View {
    let phase: VisualModePhase
    let typedHandle: String
    let selectingMinimizedWindow: Bool
    let selectedWindowTitle: String?
    let pendingRow: Int?
    let pendingColumn: Int?
    let startCell: GridCell?
    let rows: [Character]
    let columns: [Character]
    let workspaceNumber: Int?
    let windowPickerAction: WindowPickerAction
    let conflictQueueCount: Int
    let conflictQueueTotal: Int

    var body: some View {
        VStack {
            Text(phase == .choosingCell ? displayWindowTitle : status)
                .font(.headline)
                .lineLimit(1)
                .foregroundStyle(.white)
                .padding(.horizontal, 16)
                .padding(.vertical, 10)
                .background(.black.opacity(0.82), in: RoundedRectangle(cornerRadius: 12))
                .padding(.top, 16)
            Spacer()
        }
    }

    private var status: String {
        let rowLabels = rows.map(String.init).joined(separator: " ")
        let columnLabels = columns.map(String.init).joined(separator: " ")
        let corner = startCell == nil ? "start" : "end"
        if phase == .choosingWindow, typedHandle.isEmpty, windowPickerAction != .arrange {
            return switch windowPickerAction {
            case .minimize: "Minimize mode · choose windows"
            case .close: "Close mode · choose windows"
            case .arrange: "Choose a window"
            }
        }
        return switch phase {
        case .choosingWindow:
            typedHandle.isEmpty
                ? workspaceNumber.map { "Workspace \($0) · Choose a window · 1–9: switch workspace" }
                    ?? "Choose a window · C: close · M: minimize · N: minimized · 1–9: workspace"
                : selectingMinimizedWindow
                    ? typedHandle.isEmpty ? "Minimized windows · choose a handle" : "Minimized window: N \(typedHandle)"
                    : "Window: \(typedHandle)"
        case .choosingCell:
            if pendingRow != nil {
                "Choose column (left hand): \(columnLabels)"
            } else if pendingColumn != nil {
                "Choose row (right hand): \(rowLabels)"
            } else {
                "Choose \(corner) · columns \(columnLabels) · rows \(rowLabels)"
            }
        }
    }

    private var displayWindowTitle: String {
        if conflictQueueTotal > 0 {
            let current = conflictQueueTotal - conflictQueueCount
            let title = selectedWindowTitle.flatMap { $0.isEmpty ? nil : $0 }
                ?? "Untitled Window"
            return "Resolve conflict \(current)/\(conflictQueueTotal) · \(title)"
        }
        guard let selectedWindowTitle, !selectedWindowTitle.isEmpty else {
            return "Untitled Window"
        }
        return selectedWindowTitle
    }
}

private extension CGRect {
    var area: CGFloat {
        guard !isNull else {
            return 0
        }
        return width * height
    }
}
