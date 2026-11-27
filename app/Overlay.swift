import AppKit
import WebKit

enum Speaker: String {
    case them, me
    var label: String { self == .them ? L("Интервьюер", "Interviewer") : L("Я", "Me") }
    var color: NSColor { self == .them ? .systemTeal : .systemOrange }
}

/// Borderless panel that can take keyboard focus (for the Ask field) without activating the app.
final class OverlayPanel: NSPanel {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
}

final class DragBar: NSView {
    override func mouseDown(with event: NSEvent) { window?.performDrag(with: event) }
}

/// One coach answer.
struct CoachCard {
    var mode: String
    var question: String
    var text = ""
    var meta = ""
    var state = "streaming"     // streaming | done | stopped | error
}

final class Overlay: NSObject, NSTextFieldDelegate, WKScriptMessageHandler, WKNavigationDelegate {
    let panel: OverlayPanel
    private let transcriptView: NSTextView
    private let coachWeb: WKWebView
    private var webReady = false
    private var coachRenderPending = false
    private var coachScrollRequested = false
    private let split: NSSplitView
    private let transcriptScroll: NSScrollView
    private let statusLabel = NSTextField(labelWithString: "starting…")
    private let indicators = NSTextField(labelWithString: "")
    let askField = NSTextField()

    let hintButton = Overlay.button("Hint", L("Подсказка к последнему вопросу (⌘1). Во время ответа — начать заново.", "Hint for the last question (⌘1). While answering: start over."))
    let expandButton = Overlay.button("Expand", L("Развернуть последнюю подсказку глубже (⌥⌘3)", "Go deeper on the last question (⌥⌘3)"))
    let feedbackButton = Overlay.button("Feedback", L("Оценка моего последнего ответа (⌥⌘2)", "Rate my last answer (⌥⌘2)"))
    let diagramButton = Overlay.button("Diagram", L("Схема архитектуры + таблица trade-off (⌥⌘4)", "Architecture diagram + trade-off table (⌥⌘4)"))
    let stopButton = Overlay.button("■", L("Остановить ответ (⌥⌘0)", "Stop the answer (⌥⌘0)"))
    let loginButton = Overlay.button("Login to Claude", L("Откроет Terminal с `claude setup-token`: отдельный долгоживущий токен для Interview Copilot", "Opens Terminal with `claude setup-token`: a dedicated long-lived token for Interview Copilot"))
    let settingsButton = Overlay.button("⚙︎", L("Settings и промпты", "Settings and prompts"))

    var onAsk: ((String) -> Void)?

    // transcript model
    private(set) var finals: [(Speaker, String)] = []
    private var partials: [Speaker: String] = [:]
    private(set) var sentToWindowUpTo = 0      // for Send ➤ (paste into a window)
    private var renderPending = false

    // coach model
    private var cards: [CoachCard] = []
    private var banner = ""                   // persistent notice above the cards (login, warnings)
    private var activity: (them: Bool, me: Bool) = (false, false)
    private var claudeState = "…"

    var fontSize: CGFloat = 15 { didSet { scheduleRender(); renderCoach() } }

    static func button(_ title: String, _ tip: String) -> NSButton {
        let b = NSButton(title: title, target: nil, action: nil)
        b.bezelStyle = .inline
        b.controlSize = .small
        b.font = .systemFont(ofSize: 11, weight: .semibold)
        b.toolTip = tip
        b.sizeToFit()
        return b
    }

    override init() {
        let screen = NSScreen.main?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
        let w: CGFloat = 680, h: CGFloat = 380
        let rect = NSRect(x: screen.maxX - w - 20, y: screen.minY + 40, width: w, height: h)
        let panel = OverlayPanel(contentRect: rect, styleMask: [.borderless, .nonactivatingPanel, .resizable],
                                 backing: .buffered, defer: false)
        self.panel = panel
        panel.level = .statusBar
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.hidesOnDeactivate = false
        panel.isMovable = true
        panel.becomesKeyOnlyIfNeeded = true
        panel.minSize = NSSize(width: 420, height: 180)
        // Excluded from screenshots / recording / sharing — except in demo mode (IC_DEMO), which exists to take screenshots.
        if ProcessInfo.processInfo.environment["IC_DEMO"] == nil { panel.sharingType = .none }
        panel.setFrameAutosaveName("ZoomCaptionsOverlay3")
        if !NSScreen.screens.contains(where: { $0.visibleFrame.intersects(panel.frame) }) {
            panel.setFrame(rect, display: false)  // saved position is on a display that is gone
        }

        let bg = NSVisualEffectView(frame: NSRect(origin: .zero, size: panel.frame.size))
        bg.material = .hudWindow
        bg.state = .active
        bg.blendingMode = .behindWindow
        bg.wantsLayer = true
        bg.layer?.cornerRadius = 12
        bg.layer?.masksToBounds = true
        bg.autoresizingMask = [.width, .height]
        panel.contentView = bg
        let size = bg.frame.size

        // top bar: status · indicators · buttons
        let bar = DragBar(frame: NSRect(x: 0, y: size.height - 26, width: size.width, height: 26))
        bar.autoresizingMask = [.width, .minYMargin]
        bg.addSubview(bar)

        let split = NSSplitView(frame: NSRect(x: 6, y: 6, width: size.width - 12, height: size.height - 34))
        self.split = split
        split.isVertical = false
        split.dividerStyle = .thin
        split.autoresizingMask = [.width, .height]

        func makeText(_ height: CGFloat, _ width: CGFloat) -> (NSScrollView, NSTextView) {
            let scroll = NSScrollView(frame: NSRect(x: 0, y: 0, width: width, height: height))
            scroll.drawsBackground = false
            scroll.hasVerticalScroller = true
            scroll.scrollerStyle = .overlay
            scroll.autoresizingMask = [.width, .height]
            let tv = NSTextView(frame: scroll.bounds)
            tv.isEditable = false
            tv.isSelectable = true
            tv.drawsBackground = false
            tv.textContainerInset = NSSize(width: 4, height: 4)
            tv.autoresizingMask = [.width]
            tv.isVerticallyResizable = true
            tv.textContainer?.widthTracksTextView = true
            scroll.documentView = tv
            return (scroll, tv)
        }
        let (s1, t1) = makeText(split.frame.height * 0.42, split.frame.width)
        transcriptScroll = s1
        transcriptView = t1
        let coachBox = NSView(frame: NSRect(x: 0, y: 0, width: split.frame.width, height: split.frame.height * 0.58))
        // Coach answers render as HTML: markdown tables, code, and Mermaid architecture diagrams.
        let cfg = WKWebViewConfiguration()
        let web = WKWebView(frame: NSRect(x: 0, y: 28, width: coachBox.frame.width, height: coachBox.frame.height - 28),
                            configuration: cfg)
        web.autoresizingMask = [.width, .height]
        web.setValue(false, forKey: "drawsBackground")      // let the HUD blur show through
        web.allowsMagnification = true
        coachWeb = web
        coachBox.addSubview(web)
        askField.frame = NSRect(x: 2, y: 2, width: coachBox.frame.width - 4, height: 22)
        askField.autoresizingMask = [.width, .maxYMargin]
        askField.placeholderString = L("Спросить коуча… (Enter)", "Ask the coach… (Enter)")
        askField.font = .systemFont(ofSize: 12)
        askField.bezelStyle = .roundedBezel
        askField.focusRingType = .none
        coachBox.addSubview(askField)
        split.addSubview(s1)
        split.addSubview(coachBox)
        bg.addSubview(split)

        super.init()

        coachWeb.configuration.userContentController.add(self, name: "zc")
        coachWeb.navigationDelegate = self
        if let page = Bundle.main.url(forResource: "coach", withExtension: "html", subdirectory: "web") {
            coachWeb.loadFileURL(page, allowingReadAccessTo: page.deletingLastPathComponent())
        } else {
            coachWeb.loadHTMLString("<p style='color:red;font:12px -apple-system'>web/coach.html missing from the app bundle — rebuild with ./build.sh</p>", baseURL: nil)
        }
        askField.delegate = self
        askField.target = self
        askField.action = #selector(askEntered)

        var x = size.width - 8
        for b in [settingsButton, stopButton, feedbackButton, diagramButton, expandButton, hintButton, loginButton] {
            x -= b.frame.width + 4
            b.frame.origin = NSPoint(x: x, y: 3)
            b.autoresizingMask = [.minXMargin]
            bar.addSubview(b)
        }
        loginButton.contentTintColor = .systemRed
        loginButton.isHidden = true
        stopButton.isHidden = true
        statusLabel.font = .systemFont(ofSize: 11, weight: .medium)
        statusLabel.textColor = .secondaryLabelColor
        statusLabel.lineBreakMode = .byTruncatingTail
        statusLabel.frame = NSRect(x: 12, y: 5, width: 220, height: 16)
        statusLabel.autoresizingMask = [.width]
        bar.addSubview(statusLabel)
        indicators.font = .systemFont(ofSize: 11, weight: .medium)
        indicators.frame = NSRect(x: 12, y: 5, width: 200, height: 16)
        bar.addSubview(indicators)
        layoutBar()

        split.adjustSubviews()
        split.setPosition(split.frame.height * 0.42, ofDividerAt: 0)
        renderCoach()
        renderIndicators()
    }

    /// Status text takes whatever room the indicators and buttons leave.
    private func layoutBar() {
        let left = [loginButton, hintButton].first { !$0.isHidden }?.frame.minX ?? (panel.frame.width - 200)
        indicators.sizeToFit()
        indicators.frame.origin = NSPoint(x: left - indicators.frame.width - 10, y: 5)
        statusLabel.frame = NSRect(x: 12, y: 5, width: max(40, indicators.frame.minX - 18), height: 16)
    }

    // MARK: status & indicators

    func setStatus(_ s: String) { statusLabel.stringValue = s }

    func setActivity(them: Bool, me: Bool) {
        activity = (them, me)
        renderIndicators()
    }

    func setClaude(_ state: String, loggedIn: Bool) {
        claudeState = state
        loginButton.isHidden = loggedIn
        hintButton.isEnabled = loggedIn
        expandButton.isEnabled = loggedIn
        feedbackButton.isEnabled = loggedIn
        diagramButton.isEnabled = loggedIn
        layoutBar()
        renderIndicators()
    }

    func setBusy(_ busy: Bool) {
        stopButton.isHidden = !busy
    }

    var micOn = true { didSet { renderIndicators() } }

    /// Demo screenshots: give the transcript `points` of height and the rest to the Coach.
    func setTranscriptHeight(_ points: CGFloat) { split.setPosition(points, ofDividerAt: 0) }

    /// Re-apply texts after the speech (= UI) language changed.
    func applyLanguage() {
        askField.placeholderString = L("Спросить коуча… (Enter)", "Ask the coach… (Enter)")
        renderIndicators()
        renderTranscript()
        renderCoach()
    }

    private func renderIndicators() {
        let s = NSMutableAttributedString()
        func dot(_ label: String, _ active: Bool, _ enabled: Bool = true) {
            let color: NSColor = !enabled ? .tertiaryLabelColor : (active ? .systemGreen : .secondaryLabelColor)
            s.append(NSAttributedString(string: "● ", attributes: [.foregroundColor: color, .font: NSFont.systemFont(ofSize: 10)]))
            s.append(NSAttributedString(string: label + "  ", attributes: [.foregroundColor: enabled ? NSColor.secondaryLabelColor : .tertiaryLabelColor,
                                                                             .font: NSFont.systemFont(ofSize: 11, weight: .medium)]))
        }
        dot(L("Звонок", "Call"), activity.them)
        dot("Mic", activity.me, micOn)
        s.append(NSAttributedString(string: claudeState, attributes: [.foregroundColor: NSColor.secondaryLabelColor,
                                                                       .font: NSFont.systemFont(ofSize: 11, weight: .medium)]))
        indicators.attributedStringValue = s
        layoutBar()
    }

    func applyAppearance() {
        panel.alphaValue = CGFloat(Prefs.opacity)
        fontSize = CGFloat(Prefs.fontSize)
        let compact = Prefs.compact
        if transcriptScroll.isHidden != compact {
            transcriptScroll.isHidden = compact
            split.adjustSubviews()
            if !compact { split.setPosition(split.frame.height * 0.42, ofDividerAt: 0) }
        }
    }

    // MARK: transcript

    func addFinal(_ speaker: Speaker, _ t: String) {
        finals.append((speaker, t))
        partials[speaker] = nil
        scheduleRender()
    }

    func setPartial(_ speaker: Speaker, _ t: String) {
        partials[speaker] = t.isEmpty ? nil : t
        scheduleRender()
    }

    func clearTranscript() {
        finals = []
        partials = [:]
        sentToWindowUpTo = 0
        scheduleRender()
    }

    func labelled(_ range: Range<Int>) -> [String] {
        finals[range].map { "\($0.0.label): \($0.1)" }
    }

    var finalsCount: Int { finals.count }

    func currentLines() -> [String] {
        [Speaker.them, .me].compactMap { sp in partials[sp].map { "\(sp.label): \($0)" } }
    }

    /// Last thing the interviewer said (for the card header).
    func lastQuestion() -> String {
        if let p = partials[.them] { return p }
        return finals.last { $0.0 == .them }?.1 ?? ""
    }

    func unsentForWindow() -> (text: String, upTo: Int) {
        var lines = labelled(min(sentToWindowUpTo, finals.count)..<finals.count)
        lines += currentLines()
        return (lines.joined(separator: "\n"), finals.count)
    }

    func markSentToWindow(upTo n: Int) {
        sentToWindowUpTo = n
        scheduleRender()
    }

    /// Coalesce bursts of updates into one redraw per run-loop turn.
    private func scheduleRender() {
        guard !renderPending else { return }
        renderPending = true
        DispatchQueue.main.async { [weak self] in
            self?.renderPending = false
            self?.renderTranscript()
        }
    }

    private func renderTranscript() {
        let s = NSMutableAttributedString()
        let para = NSMutableParagraphStyle()
        para.paragraphSpacing = 4
        let font = NSFont.systemFont(ofSize: fontSize)
        let start = max(0, finals.count - 250)        // render only the tail; the full history stays in memory
        func line(_ sp: Speaker, _ text: String, dim: Bool, partial: Bool) {
            if s.length > 0 { s.append(NSAttributedString(string: "\n")) }
            s.append(NSAttributedString(string: sp.label + ": ", attributes: [
                .font: NSFont.systemFont(ofSize: fontSize, weight: .semibold),
                .foregroundColor: dim ? sp.color.withAlphaComponent(0.55) : sp.color, .paragraphStyle: para,
            ]))
            let color: NSColor = partial ? .secondaryLabelColor : (dim ? .tertiaryLabelColor : .labelColor)
            s.append(NSAttributedString(string: text, attributes: [.font: font, .foregroundColor: color, .paragraphStyle: para]))
        }
        if finals.isEmpty && partials.isEmpty {
            s.append(NSAttributedString(string: L("Здесь появится диалог: «Интервьюер» — звук Zoom, «Я» — ваш микрофон.", "The conversation shows up here: «Interviewer» is the call audio, «Me» is your microphone."),
                                        attributes: [.font: NSFont.systemFont(ofSize: 12), .foregroundColor: NSColor.tertiaryLabelColor]))
        }
        for i in start..<finals.count { line(finals[i].0, finals[i].1, dim: i < sentToWindowUpTo, partial: false) }
        for sp in [Speaker.them, .me] { if let p = partials[sp] { line(sp, p, dim: false, partial: true) } }
        let atBottom = isScrolledToBottom(transcriptView)
        transcriptView.textStorage?.setAttributedString(s)
        if atBottom { transcriptView.scrollToEndOfDocument(nil) }
    }

    /// Don't yank the view down while the user is reading something above.
    private func isScrolledToBottom(_ tv: NSTextView) -> Bool {
        guard let clip = tv.enclosingScrollView?.contentView else { return true }
        return clip.bounds.maxY >= tv.frame.height - 40
    }

    // MARK: coach cards

    func coachStart(mode: String, question: String) {
        cards.append(CoachCard(mode: mode, question: question))
        if cards.count > 30 { cards.removeFirst(cards.count - 30) }
        renderCoach(scrollToEnd: true)
    }

    func coachAppend(_ delta: String) {
        guard !cards.isEmpty else { return }
        cards[cards.count - 1].text += delta
        renderCoach(scrollToEnd: true)
    }

    func coachFinish(state: String, meta: String, extra: String = "") {
        guard !cards.isEmpty else { return }
        cards[cards.count - 1].state = state
        cards[cards.count - 1].meta = meta
        if !extra.isEmpty { cards[cards.count - 1].text += extra }
        renderCoach(scrollToEnd: true)
    }

    func setBanner(_ text: String) {
        banner = text
        renderCoach()
    }

    func clearCards() {
        cards = []
        renderCoach()
    }

    @objc private func askEntered() {
        let t = askField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !t.isEmpty else { return }
        askField.stringValue = ""
        onAsk?(t)
        panel.makeFirstResponder(nil)
    }

    // MARK: coach web view

    func userContentController(_ c: WKUserContentController, didReceive message: WKScriptMessage) {
        guard let msg = message.body as? String else { return }
        if msg == "ready" {
            webReady = true
            AppLog.write("coach view ready")
            renderCoach(scrollToEnd: true)
        } else {
            AppLog.write("coach view: \(msg)")
        }
    }

    /// Only the bundled page itself may load; links in answers never navigate.
    func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction,
                 decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
        decisionHandler(action.request.url?.isFileURL == true && action.navigationType == .other ? .allow : .cancel)
    }

    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        webReady = false
        webView.reload()                         // WebContent crashed: reload and re-render on "ready"
    }

    /// Coalesce streaming deltas into at most ~12 redraws per second.
    private func renderCoach(scrollToEnd: Bool = false) {
        if scrollToEnd { coachScrollRequested = true }
        guard !coachRenderPending else { return }
        coachRenderPending = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.08) { [weak self] in
            self?.coachRenderPending = false
            self?.pushCoachState()
        }
    }

    private func pushCoachState() {
        guard webReady else { return }
        coachWeb.appearance = panel.effectiveAppearance
        let titles = ["hint": "HINT", "expand": "EXPAND", "feedback": "FEEDBACK", "ask": "ASK", "debrief": "DEBRIEF", "diagram": "DIAGRAM"]
        let payload: [[String: Any]] = cards.enumerated().map { i, c in
            var head = "◆ " + (titles[c.mode] ?? c.mode.uppercased())
            if !c.question.isEmpty { head += "  ·  " + c.question }
            var meta = c.meta
            if c.state == "stopped" { meta = L("остановлено", "stopped") + (meta.isEmpty ? "" : " · " + meta) }
            return ["head": head, "text": c.text, "meta": meta, "state": c.state, "old": i < cards.count - 1]
        }
        let state: [String: Any] = [
            "cards": payload, "banner": banner, "lang": Prefs.language == "en" ? "en" : "ru", "fontSize": Double(fontSize - 1), "scroll": coachScrollRequested,
            "empty": L("Coach: ⌘1 Hint — подсказка к вопросу · ⌥⌘3 Expand — глубже · ⌥⌘4 Diagram — схема архитектуры · ⌥⌘2 Feedback — разбор ответа · поле ниже — свой вопрос · Debrief в меню CC.", "Coach: ⌘1 Hint for the question · ⌥⌘3 Expand to go deeper · ⌥⌘4 Diagram of the architecture · ⌥⌘2 Feedback on your answer · the field below for your own question · Debrief in the CC menu."),
        ]
        coachScrollRequested = false
        guard let data = try? JSONSerialization.data(withJSONObject: state), let json = String(data: data, encoding: .utf8) else { return }
        coachWeb.evaluateJavaScript("window.zcRender && zcRender(\(json))", completionHandler: nil)
    }
}
