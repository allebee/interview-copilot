import AppKit
import ApplicationServices

/// Sends text to a chosen window (e.g. a Claude Code terminal or the Claude app):
/// raises that window, pastes the text with ⌘V and presses Return.
/// Needs Accessibility permission (System Settings → Privacy & Security → Accessibility).
final class Sender {
    private(set) var targetPID: pid_t?
    private var targetWindow: AXUIElement?
    private(set) var targetName = ""

    var hasTarget: Bool { targetPID != nil }

    @discardableResult
    func ensureTrusted(prompt: Bool = true) -> Bool {
        let opts = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: prompt] as CFDictionary
        return AXIsProcessTrustedWithOptions(opts)
    }

    /// Remember the frontmost app and its focused window as the send target.
    func captureFrontmost() -> Bool {
        guard let app = NSWorkspace.shared.frontmostApplication,
              app.processIdentifier != ProcessInfo.processInfo.processIdentifier else { return false }
        targetPID = app.processIdentifier
        targetWindow = nil
        var title = ""
        let axApp = AXUIElementCreateApplication(app.processIdentifier)
        var w: CFTypeRef?
        if AXUIElementCopyAttributeValue(axApp, kAXFocusedWindowAttribute as CFString, &w) == .success, let w {
            let win = w as! AXUIElement
            targetWindow = win
            var t: CFTypeRef?
            if AXUIElementCopyAttributeValue(win, kAXTitleAttribute as CFString, &t) == .success, let s = t as? String {
                title = s
            }
        }
        let appName = app.localizedName ?? "app"
        targetName = title.isEmpty ? appName : "\(appName) — \(title.prefix(40))"
        return true
    }

    func send(_ text: String, completion: @escaping (String?) -> Void) {
        guard let pid = targetPID, let app = NSRunningApplication(processIdentifier: pid), !app.isTerminated else {
            completion("target window is gone — pick it again")
            return
        }
        guard ensureTrusted() else {
            completion("grant Accessibility to Interview Copilot, then try again")
            return
        }
        app.activate(options: [])
        if let win = targetWindow {
            AXUIElementSetAttributeValue(win, kAXMainAttribute as CFString, kCFBooleanTrue)
            AXUIElementPerformAction(win, kAXRaiseAction as CFString)
        }
        // Paste only once the target really is in front — never into whatever else has focus.
        func attempt(_ left: Int) {
            guard NSWorkspace.shared.frontmostApplication?.processIdentifier == pid else {
                if left > 0 {
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { attempt(left - 1) }
                } else {
                    completion("could not bring \(targetName) to the front — nothing was pasted")
                }
                return
            }
            let pb = NSPasteboard.general
            let saved = Sender.snapshot(pb)
            pb.clearContents()
            pb.setString(text, forType: .string)
            Sender.key(9, flags: .maskCommand)     // ⌘V
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) {
                Sender.key(36)                      // Return
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) {
                    Sender.restore(pb, saved)       // give the user their clipboard back (all types)
                    completion(nil)
                }
            }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { attempt(8) }
    }

    private static func snapshot(_ pb: NSPasteboard) -> [[NSPasteboard.PasteboardType: Data]] {
        (pb.pasteboardItems ?? []).map { item in
            var d: [NSPasteboard.PasteboardType: Data] = [:]
            for t in item.types { if let v = item.data(forType: t) { d[t] = v } }
            return d
        }
    }

    private static func restore(_ pb: NSPasteboard, _ saved: [[NSPasteboard.PasteboardType: Data]]) {
        pb.clearContents()
        guard !saved.isEmpty else { return }
        let items: [NSPasteboardItem] = saved.map { dict in
            let it = NSPasteboardItem()
            for (t, v) in dict { it.setData(v, forType: t) }
            return it
        }
        pb.writeObjects(items)
    }

    private static func key(_ code: CGKeyCode, flags: CGEventFlags = []) {
        let src = CGEventSource(stateID: .combinedSessionState)
        for down in [true, false] {
            let e = CGEvent(keyboardEventSource: src, virtualKey: code, keyDown: down)
            e?.flags = flags
            e?.post(tap: .cghidEventTap)
        }
    }
}
