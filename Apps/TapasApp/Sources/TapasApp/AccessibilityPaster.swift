import AppKit
@preconcurrency import ApplicationServices
import Foundation
import TapasCore

@MainActor
func promptAccessibilityTrust() {
    // Register the running copy before opening Settings, which may contain an older build.
    let options = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
    _ = AXIsProcessTrustedWithOptions(options)
    NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility")!)
}

/// AX first. Fallback preserves every clipboard representation, not just plain text.
@MainActor
final class RoutingPaster: TextPaster {
    var practiceMode = false
    var target: NSRunningApplication?
    var onPractice: ((String) -> Void)?

    func paste(_ text: String) async throws {
        if practiceMode { onPractice?(text); return }
        let front = NSWorkspace.shared.frontmostApplication
        tapasLog("paste target=\(describe(target)) terminated=\(target?.isTerminated ?? true) front=\(describe(front)) chars=\(text.count)")
        guard AXIsProcessTrusted() else {
            tapasLog("paste failed: accessibility not trusted")
            throw AccessibilityDenied()
        }
        guard let target, !target.isTerminated,
              front?.processIdentifier == target.processIdentifier else {
            tapasLog("paste failed: destination changed")
            throw PasteFailure.destinationChanged
        }
        // Electron apps (Slack, Discord, …) report AX text writes as successful but drop them.
        if !isElectron(target), insert(text, into: target.processIdentifier) {
            tapasLog("paste via AX selected text")
            return
        }
        tapasLog("paste via clipboard + Cmd-V")
        let board = NSPasteboard.general
        let oldItems = (board.pasteboardItems ?? []).map { item in
            item.types.compactMap { type in item.data(forType: type).map { (type, $0) } }
        }
        board.clearContents()
        let wroteText = board.setString(text, forType: .string)
        let ownChange = board.changeCount
        defer {
            // A new user copy wins; otherwise restore rich text, images, files, etc.
            if board.changeCount == ownChange {
                board.clearContents()
                let restored = oldItems.map { values in
                    let item = NSPasteboardItem()
                    for (type, data) in values { item.setData(data, forType: type) }
                    return item
                }
                board.writeObjects(restored)
            }
        }
        guard wroteText else {
            tapasLog("paste failed: clipboard write")
            throw PasteFailure.clipboardUnavailable
        }
        guard let source = CGEventSource(stateID: .hidSystemState),
              let down = CGEvent(keyboardEventSource: source, virtualKey: 9, keyDown: true),
              let up = CGEvent(keyboardEventSource: source, virtualKey: 9, keyDown: false) else {
            tapasLog("paste failed: key event creation")
            throw PasteFailure.clipboardUnavailable
        }
        down.flags = .maskCommand; up.flags = .maskCommand
        down.post(tap: .cghidEventTap); up.post(tap: .cghidEventTap)
        try await Task.sleep(for: .milliseconds(250))
    }

    private func isElectron(_ app: NSRunningApplication) -> Bool {
        guard let bundle = app.bundleURL else { return false }
        let framework = bundle.appendingPathComponent("Contents/Frameworks/Electron Framework.framework")
        return FileManager.default.fileExists(atPath: framework.path)
    }

    private func describe(_ app: NSRunningApplication?) -> String {
        guard let app else { return "nil" }
        return "\(app.bundleIdentifier ?? "?")[\(app.processIdentifier)]"
    }

    private func insert(_ text: String, into pid: pid_t) -> Bool {
        let app = AXUIElementCreateApplication(pid)
        var focused: CFTypeRef?
        let copy = AXUIElementCopyAttributeValue(app, kAXFocusedUIElementAttribute as CFString, &focused)
        guard copy == .success, let focused, CFGetTypeID(focused) == AXUIElementGetTypeID() else {
            tapasLog("paste AX focused element unavailable: \(copy.rawValue)")
            return false
        }
        let element = unsafeDowncast(focused, to: AXUIElement.self)
        let set = AXUIElementSetAttributeValue(element, kAXSelectedTextAttribute as CFString, text as CFTypeRef)
        if set != .success { tapasLog("paste AX set selected text failed: \(set.rawValue)") }
        return set == .success
    }
}

enum PasteFailure: Error { case destinationChanged, clipboardUnavailable }
