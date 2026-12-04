import AppKit
import ApplicationServices
import CoreGraphics
import Observation

@MainActor
@Observable
final class WindowTiler {
    static let shared = WindowTiler()

    let columns = 4
    let rows = 4

    private(set) var accessibilityGranted: Bool
    private(set) var screenRecordingGranted: Bool
    @ObservationIgnored private var notificationTokens: [NSObjectProtocol] = []

    private init() {
        accessibilityGranted = AXIsProcessTrusted()
        screenRecordingGranted = CGPreflightScreenCaptureAccess()
        let center = NotificationCenter.default
        for name in [
            NSMenu.didBeginTrackingNotification,
            NSApplication.didBecomeActiveNotification
        ] {
            let token = center.addObserver(
                forName: name,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                Task { @MainActor in
                    self?.refreshPermissions()
                }
            }
            notificationTokens.append(token)
        }
    }

    var isAccessibilityGranted: Bool {
        AXIsProcessTrusted()
    }

    var isScreenRecordingGranted: Bool {
        CGPreflightScreenCaptureAccess()
    }

    func refreshPermissions() {
        accessibilityGranted = AXIsProcessTrusted()
        screenRecordingGranted = CGPreflightScreenCaptureAccess()
    }

    @discardableResult
    func requestAccessibilityPermission() -> Bool {
        let options = [
            kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true
        ] as CFDictionary
        let granted = AXIsProcessTrustedWithOptions(options)
        refreshPermissions()
        return granted
    }

    @discardableResult
    func requestScreenRecordingPermission(openSettingsIfDenied: Bool = false) -> Bool {
        if CGPreflightScreenCaptureAccess() {
            refreshPermissions()
            return true
        }
        let granted = CGRequestScreenCaptureAccess()
        refreshPermissions()
        if !granted, openSettingsIfDenied {
            openScreenRecordingSettings()
        }
        return granted
    }

    private func openScreenRecordingSettings() {
        guard let url = URL(
            string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture"
        ) else {
            return
        }
        NSWorkspace.shared.open(url)
    }

    func tileFocusedWindowToLeftHalf() {
        guard isAccessibilityGranted else {
            requestAccessibilityPermission()
            return
        }

        guard
            let application = NSWorkspace.shared.frontmostApplication,
            application.processIdentifier != ProcessInfo.processInfo.processIdentifier
        else {
            NSSound.beep()
            return
        }

        let appElement = AXUIElementCreateApplication(application.processIdentifier)
        var windowValue: CFTypeRef?
        guard
            AXUIElementCopyAttributeValue(
                appElement,
                kAXFocusedWindowAttribute as CFString,
                &windowValue
            ) == .success,
            let windowValue,
            CFGetTypeID(windowValue) == AXUIElementGetTypeID()
        else {
            NSSound.beep()
            return
        }

        let window = unsafeDowncast(windowValue, to: AXUIElement.self)
        guard let screen = screenContaining(window: window) ?? NSScreen.main else {
            NSSound.beep()
            return
        }

        let visibleFrame = screen.visibleFrame
        let targetFrame = CGRect(
            x: visibleFrame.minX,
            y: visibleFrame.minY,
            width: visibleFrame.width * CGFloat(2) / CGFloat(columns),
            height: visibleFrame.height * CGFloat(rows) / CGFloat(rows)
        )

        set(frame: targetFrame, for: window)
    }

    func tile(
        _ target: WindowTarget,
        fromRow: Int,
        fromColumn: Int,
        throughRow: Int,
        throughColumn: Int,
        rowCount: Int,
        columnCount: Int
    ) {
        guard
            isAccessibilityGranted,
            (0..<rowCount).contains(fromRow),
            (0..<columnCount).contains(fromColumn),
            (0..<rowCount).contains(throughRow),
            (0..<columnCount).contains(throughColumn),
            let screen = NSScreen.screens.max(by: {
                $0.frame.intersection(target.frame).area
                    < $1.frame.intersection(target.frame).area
            }),
            let window = accessibilityWindow(matching: target)
        else {
            NSSound.beep()
            return
        }

        let visibleFrame = screen.visibleFrame
        let cellWidth = visibleFrame.width / CGFloat(columnCount)
        let cellHeight = visibleFrame.height / CGFloat(rowCount)
        let firstRow = min(fromRow, throughRow)
        let lastRow = max(fromRow, throughRow)
        let firstColumn = min(fromColumn, throughColumn)
        let lastColumn = max(fromColumn, throughColumn)
        let left = firstColumn == 0
            ? visibleFrame.minX
            : visibleFrame.minX + CGFloat(firstColumn) * cellWidth
        let right = lastColumn == columnCount - 1
            ? visibleFrame.maxX
            : visibleFrame.minX + CGFloat(lastColumn + 1) * cellWidth
        let top = firstRow == 0
            ? visibleFrame.maxY
            : visibleFrame.maxY - CGFloat(firstRow) * cellHeight
        let bottom = lastRow == rowCount - 1
            ? visibleFrame.minY
            : visibleFrame.maxY - CGFloat(lastRow + 1) * cellHeight
        let targetFrame = CGRect(
            x: left,
            y: bottom,
            width: right - left,
            height: top - bottom
        )
        set(frame: targetFrame, for: window)
        TilingStore.shared.record(
            window: target,
            firstRow: firstRow,
            lastRow: lastRow,
            firstColumn: firstColumn,
            lastColumn: lastColumn,
            rowCount: rowCount,
            columnCount: columnCount
        )
    }

    @discardableResult
    func moveWithoutResizing(_ target: WindowTarget, to frame: CGRect) -> Bool {
        guard isAccessibilityGranted,
              let window = accessibilityWindow(matching: target),
              let primaryScreen = NSScreen.screens.first else {
            NSSound.beep()
            return false
        }
        var position = CGPoint(
            x: frame.minX,
            y: primaryScreen.frame.maxY - frame.maxY
        )
        guard let positionValue = AXValueCreate(.cgPoint, &position) else {
            NSSound.beep()
            return false
        }
        let result = AXUIElementSetAttributeValue(
            window,
            kAXPositionAttribute as CFString,
            positionValue
        )
        if result == .success {
            TilingStore.shared.removeAssignment(for: target)
        } else {
            NSSound.beep()
        }
        return result == .success
    }

    /// A deminiaturized window can appear in WindowServer before its application
    /// is ready to accept Accessibility frame mutations. Probe the exact setters
    /// used by tiling without changing the window's current frame.
    func isReadyForFrameMutation(_ target: WindowTarget) -> Bool {
        guard isAccessibilityGranted,
              let window = accessibilityWindow(matching: target),
              let position = pointAttribute(kAXPositionAttribute, of: window),
              let size = sizeAttribute(kAXSizeAttribute, of: window) else {
            return false
        }

        var minimizedValue: CFTypeRef?
        if AXUIElementCopyAttributeValue(
            window,
            kAXMinimizedAttribute as CFString,
            &minimizedValue
        ) == .success,
           (minimizedValue as? NSNumber)?.boolValue == true {
            return false
        }

        var mutablePosition = position
        var mutableSize = size
        guard let positionValue = AXValueCreate(.cgPoint, &mutablePosition),
              let sizeValue = AXValueCreate(.cgSize, &mutableSize) else {
            return false
        }
        return AXUIElementSetAttributeValue(
            window,
            kAXPositionAttribute as CFString,
            positionValue
        ) == .success && AXUIElementSetAttributeValue(
            window,
            kAXSizeAttribute as CFString,
            sizeValue
        ) == .success
    }

    func focus(_ target: WindowTarget) {
        guard
            isAccessibilityGranted,
            let window = accessibilityWindow(matching: target)
        else {
            NSSound.beep()
            return
        }

        NSRunningApplication(processIdentifier: target.processIdentifier)?.activate()
        AXUIElementPerformAction(window, kAXRaiseAction as CFString)
        AXUIElementSetAttributeValue(
            window,
            kAXMainAttribute as CFString,
            kCFBooleanTrue
        )
        AXUIElementSetAttributeValue(
            window,
            kAXFocusedAttribute as CFString,
            kCFBooleanTrue
        )
    }

    @discardableResult
    func close(_ target: WindowTarget) -> Bool {
        guard isAccessibilityGranted,
              let window = accessibilityWindow(matching: target) else {
            NSSound.beep()
            return false
        }

        var closeButtonValue: CFTypeRef?
        guard AXUIElementCopyAttributeValue(
            window,
            kAXCloseButtonAttribute as CFString,
            &closeButtonValue
        ) == .success,
        let closeButtonValue,
        CFGetTypeID(closeButtonValue) == AXUIElementGetTypeID() else {
            NSSound.beep()
            return false
        }
        let result = AXUIElementPerformAction(
            unsafeDowncast(closeButtonValue, to: AXUIElement.self),
            kAXPressAction as CFString
        )
        if result != .success { NSSound.beep() }
        return result == .success
    }

    @discardableResult
    func minimize(_ target: WindowTarget) -> Bool {
        guard isAccessibilityGranted,
              let window = accessibilityWindow(matching: target) else {
            NSSound.beep()
            return false
        }
        let result = AXUIElementSetAttributeValue(
            window,
            kAXMinimizedAttribute as CFString,
            kCFBooleanTrue
        )
        if result != .success { NSSound.beep() }
        return result == .success
    }

    @discardableResult
    func toggleFullScreen(_ target: WindowTarget) -> Bool {
        guard isAccessibilityGranted,
              let window = accessibilityWindow(matching: target) else {
            NSSound.beep()
            return false
        }
        let fullScreenAttribute = "AXFullScreen" as CFString
        var value: CFTypeRef?
        let isFullScreen = AXUIElementCopyAttributeValue(
            window,
            fullScreenAttribute,
            &value
        ) == .success && (value as? Bool == true)
        let result = AXUIElementSetAttributeValue(
            window,
            fullScreenAttribute,
            isFullScreen ? kCFBooleanFalse : kCFBooleanTrue
        )
        if result != .success { NSSound.beep() }
        return result == .success
    }

    private func accessibilityWindow(matching target: WindowTarget) -> AXUIElement? {
        let application = AXUIElementCreateApplication(target.processIdentifier)
        var value: CFTypeRef?
        guard
            AXUIElementCopyAttributeValue(
                application,
                kAXWindowsAttribute as CFString,
                &value
            ) == .success,
            let windows = value as? [AXUIElement]
        else {
            return nil
        }

        return windows.min {
            frameDistance(from: appKitFrame(of: $0), to: target.frame)
                < frameDistance(from: appKitFrame(of: $1), to: target.frame)
        }
    }

    private func appKitFrame(of window: AXUIElement) -> CGRect? {
        guard
            let position = pointAttribute(kAXPositionAttribute, of: window),
            let size = sizeAttribute(kAXSizeAttribute, of: window),
            let primaryScreen = NSScreen.screens.first
        else {
            return nil
        }

        return CGRect(
            x: position.x,
            y: primaryScreen.frame.maxY - position.y - size.height,
            width: size.width,
            height: size.height
        )
    }

    private func frameDistance(from frame: CGRect?, to target: CGRect) -> CGFloat {
        guard let frame else {
            return .greatestFiniteMagnitude
        }
        return abs(frame.minX - target.minX)
            + abs(frame.minY - target.minY)
            + abs(frame.width - target.width)
            + abs(frame.height - target.height)
    }

    private func screenContaining(window: AXUIElement) -> NSScreen? {
        guard
            let position = pointAttribute(kAXPositionAttribute, of: window),
            let size = sizeAttribute(kAXSizeAttribute, of: window),
            let primaryScreen = NSScreen.screens.first
        else {
            return nil
        }

        let appKitFrame = CGRect(
            x: position.x,
            y: primaryScreen.frame.maxY - position.y - size.height,
            width: size.width,
            height: size.height
        )

        return NSScreen.screens.max {
            $0.frame.intersection(appKitFrame).area
                < $1.frame.intersection(appKitFrame).area
        }
    }

    private func set(frame: CGRect, for window: AXUIElement) {
        guard let primaryScreen = NSScreen.screens.first else {
            return
        }

        var position = CGPoint(
            x: frame.minX,
            y: primaryScreen.frame.maxY - frame.maxY
        )
        var size = frame.size

        guard
            let positionValue = AXValueCreate(.cgPoint, &position),
            let sizeValue = AXValueCreate(.cgSize, &size)
        else {
            return
        }

        let firstPositionResult = AXUIElementSetAttributeValue(
            window,
            kAXPositionAttribute as CFString,
            positionValue
        )
        let sizeResult = AXUIElementSetAttributeValue(
            window,
            kAXSizeAttribute as CFString,
            sizeValue
        )
        let finalPositionResult = AXUIElementSetAttributeValue(
            window,
            kAXPositionAttribute as CFString,
            positionValue
        )

        if firstPositionResult != .success
            || sizeResult != .success
            || finalPositionResult != .success {
            NSSound.beep()
        }
    }

    private func pointAttribute(
        _ attribute: String,
        of element: AXUIElement
    ) -> CGPoint? {
        var value: CFTypeRef?
        guard
            AXUIElementCopyAttributeValue(
                element,
                attribute as CFString,
                &value
            ) == .success,
            let value,
            CFGetTypeID(value) == AXValueGetTypeID()
        else {
            return nil
        }

        var point = CGPoint.zero
        guard AXValueGetValue(unsafeDowncast(value, to: AXValue.self), .cgPoint, &point) else {
            return nil
        }
        return point
    }

    private func sizeAttribute(
        _ attribute: String,
        of element: AXUIElement
    ) -> CGSize? {
        var value: CFTypeRef?
        guard
            AXUIElementCopyAttributeValue(
                element,
                attribute as CFString,
                &value
            ) == .success,
            let value,
            CFGetTypeID(value) == AXValueGetTypeID()
        else {
            return nil
        }

        var size = CGSize.zero
        guard AXValueGetValue(unsafeDowncast(value, to: AXValue.self), .cgSize, &size) else {
            return nil
        }
        return size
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
