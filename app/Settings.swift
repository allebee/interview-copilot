import AppKit

// MARK: - Preferences

enum Prefs {
    private static let d = UserDefaults.standard

    static func register() {
        // The app used to be "ZoomCaptions" (bundle id local.zoomcaptions): carry its settings over once.
        if !d.bool(forKey: "migratedFromZoomCaptions") {
            for (k, v) in d.persistentDomain(forName: "local.zoomcaptions") ?? [:] where d.object(forKey: k) == nil {
                d.set(v, forKey: k)
            }
            d.set(true, forKey: "migratedFromZoomCaptions")
        }
        d.register(defaults: [
            "language": "ru", "preview": "parakeet", "echoFilter": true, "answerLength": "default",
            "coachModel": "claude-sonnet-5-5", "debriefModel": "claude-opus-5-5",
            "saveTranscripts": true, "micEnabled": true, "micVoiceProcessing": false, "micMinDb": -50.0, "opacity": 1.0, "fontSize": 15.0, "compact": false,
        ])
    }

    static var language: String { get { d.string(forKey: "language") ?? "ru" } set { d.set(newValue, forKey: "language") } }
    static var preview: String { get { d.string(forKey: "preview") ?? "parakeet" } set { d.set(newValue, forKey: "preview") } }
    static var echoFilter: Bool { get { d.bool(forKey: "echoFilter") } set { d.set(newValue, forKey: "echoFilter") } }
    static var answerLength: String { get { d.string(forKey: "answerLength") ?? "default" } set { d.set(newValue, forKey: "answerLength") } }
    static var coachModel: String { get { d.string(forKey: "coachModel") ?? "claude-sonnet-5-5" } set { d.set(newValue, forKey: "coachModel") } }
    static var debriefModel: String { get { d.string(forKey: "debriefModel") ?? "claude-opus-5-5" } set { d.set(newValue, forKey: "debriefModel") } }
    static var saveTranscripts: Bool { get { d.bool(forKey: "saveTranscripts") } set { d.set(newValue, forKey: "saveTranscripts") } }
    static var micEnabled: Bool { get { d.bool(forKey: "micEnabled") } set { d.set(newValue, forKey: "micEnabled") } }
    static var micVoiceProcessing: Bool { get { d.bool(forKey: "micVoiceProcessing") } set { d.set(newValue, forKey: "micVoiceProcessing") } }
    static var micMinDb: Double { get { d.double(forKey: "micMinDb") } set { d.set(newValue, forKey: "micMinDb") } }
    static var opacity: Double { get { d.double(forKey: "opacity") } set { d.set(newValue, forKey: "opacity") } }
    static var fontSize: Double { get { d.double(forKey: "fontSize") } set { d.set(newValue, forKey: "fontSize") } }
    static var compact: Bool { get { d.bool(forKey: "compact") } set { d.set(newValue, forKey: "compact") } }

    static let models: [(id: String, label: String)] = [
        ("claude-sonnet-5-5", "Sonnet 5.5 — быстро и умно"),
        ("claude-haiku-5-5", "Haiku 5.5 — быстрее всего"),
        ("claude-opus-5-5", "Opus 5.5 — глубже, медленнее"),
    ]
    static func modelLabel(_ id: String) -> String {
        models.first { $0.id == id }?.label.components(separatedBy: " — ").first ?? id
    }
}

// MARK: - Settings window

final class SettingsController: NSObject, NSWindowDelegate {
    /// Called when a setting that needs the STT worker restarted changes.
    var onWorkerSettingsChanged: (() -> Void)?
    var onCoachModelsChanged: (() -> Void)?
    var onAppearanceChanged: (() -> Void)?
    var onMicSettingsChanged: (() -> Void)?

    private var window: NSWindow?
    private let projectDir: String
    private var editor: NSTextView!
    private var filePopup: NSPopUpButton!
    private var editorStatus: NSTextField!
    private var loadedText = ""
    private var currentFile = ""

    // label, path relative to project, default path relative to project (nil = no default)
    private lazy var files: [(String, String, String?)] = [
        ("Context — кто я, роль, проекты", "coach/prompts/context.md", "coach/defaults/context.md"),
        ("System — правила коуча", "coach/prompts/system.md", "coach/defaults/system.md"),
        ("Hint (⌘1)", "coach/prompts/hint.md", "coach/defaults/hint.md"),
        ("Expand (⌥⌘3)", "coach/prompts/expand.md", "coach/defaults/expand.md"),
        ("Feedback (⌥⌘2)", "coach/prompts/feedback.md", "coach/defaults/feedback.md"),
        ("Diagram (⌥⌘4)", "coach/prompts/diagram.md", "coach/defaults/diagram.md"),
        ("Ask", "coach/prompts/ask.md", "coach/defaults/ask.md"),
        ("Debrief", "coach/prompts/debrief.md", "coach/defaults/debrief.md"),
        ("Knowledge — база знаний к интервью (большая)", "coach/knowledge/knowledge.md", nil),
        ("Glossary — термины для распознавания", "glossary.txt", "coach/defaults/glossary.txt"),
        ("Send prefix — для Send в окно", "send_prefix.txt", "coach/defaults/send_prefix.txt"),
    ]

    init(projectDir: String) {
        self.projectDir = projectDir
        super.init()
    }

    func show(tab: Int = 0) {
        if window == nil { build() }
        (window?.contentView?.subviews.first as? NSTabView)?.selectTabViewItem(at: tab)
        NSApp.activate(ignoringOtherApps: true)
        window?.makeKeyAndOrderFront(nil)
    }

    // MARK: build

    private func build() {
        let w = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 760, height: 560),
                         styleMask: [.titled, .closable, .resizable, .miniaturizable], backing: .buffered, defer: false)
        w.title = "Interview Copilot — Settings"
        w.minSize = NSSize(width: 620, height: 420)
        w.isReleasedWhenClosed = false
        w.delegate = self
        w.center()
        let tabs = NSTabView(frame: w.contentView!.bounds)
        tabs.autoresizingMask = [.width, .height]
        let general = NSTabViewItem(identifier: "general")
        general.label = "General"
        general.view = buildGeneral()
        let prompts = NSTabViewItem(identifier: "prompts")
        prompts.label = "Prompts"
        prompts.view = buildPrompts()
        tabs.addTabViewItem(general)
        tabs.addTabViewItem(prompts)
        w.contentView?.addSubview(tabs)
        window = w
    }

    private func popup(_ items: [(String, String)], selected: String, action: Selector) -> NSPopUpButton {
        let p = NSPopUpButton()
        for (id, label) in items {
            p.addItem(withTitle: label)
            p.lastItem?.representedObject = id
        }
        if let i = items.firstIndex(where: { $0.0 == selected }) { p.selectItem(at: i) }
        p.target = self
        p.action = action
        return p
    }

    private func check(_ title: String, _ on: Bool, _ action: Selector) -> NSButton {
        let b = NSButton(checkboxWithTitle: title, target: self, action: action)
        b.state = on ? .on : .off
        return b
    }

    private func note(_ s: String) -> NSTextField {
        let t = NSTextField(wrappingLabelWithString: s)
        t.font = .systemFont(ofSize: 11)
        t.textColor = .secondaryLabelColor
        return t
    }

    private func buildGeneral() -> NSView {
        let lang = popup([("ru", "Русский (английские термины остаются латиницей)"), ("en", "English"), ("", "Автоопределение")],
                         selected: Prefs.language, action: #selector(langChanged(_:)))
        let preview = popup([("parakeet", "Parakeet — быстро, мало нагружает GPU"), ("final", "Whisper — точнее, нагружает GPU"),
                             ("off", "Выключено — только финальные строки")],
                            selected: Prefs.preview, action: #selector(previewChanged(_:)))
        let echo = check("Фильтровать эхо (звук из динамиков, без наушников)", Prefs.echoFilter, #selector(echoChanged(_:)))
        let mic = check("Распознавать мой микрофон («Я»)", Prefs.micEnabled, #selector(micChanged(_:)))
        let save = check("Сохранять транскрипты в transcripts/", Prefs.saveTranscripts, #selector(saveChanged(_:)))
        let vp = check("Шумо- и эхоподавление микрофона (Apple Voice Processing)", Prefs.micVoiceProcessing, #selector(vpChanged(_:)))
        let sens = NSSlider(value: -Prefs.micMinDb, minValue: 30, maxValue: 60, target: self, action: #selector(sensChanged(_:)))
        sens.toolTip = "Левее — слышит только громкую близкую речь (меньше фона). Правее — слышит тише (и больше фона)."
        let length = popup([("concise", "Коротко"), ("default", "Обычно"), ("detailed", "Подробно")],
                           selected: Prefs.answerLength, action: #selector(lengthChanged(_:)))
        let model = popup(Prefs.models.map { ($0.id, $0.label) }, selected: Prefs.coachModel, action: #selector(modelChanged(_:)))
        let debrief = popup(Prefs.models.map { ($0.id, $0.label) }, selected: Prefs.debriefModel, action: #selector(debriefChanged(_:)))
        let opacity = NSSlider(value: Prefs.opacity, minValue: 0.35, maxValue: 1.0, target: self, action: #selector(opacityChanged(_:)))
        let font = NSSlider(value: Prefs.fontSize, minValue: 11, maxValue: 28, target: self, action: #selector(fontChanged(_:)))
        let compact = check("Компактный режим: только Coach, без транскрипта", Prefs.compact, #selector(compactChanged(_:)))

        let grid = NSGridView(views: [
            [NSTextField(labelWithString: "Язык речи:"), lang],
            [NSTextField(labelWithString: "Живой текст:"), preview],
            [NSTextField(labelWithString: ""), echo],
            [NSTextField(labelWithString: ""), mic],
            [NSTextField(labelWithString: ""), save],
            [NSTextField(labelWithString: ""), vp],
            [NSTextField(labelWithString: "Чувствит. микрофона:"), sens],
            [NSTextField(labelWithString: "Длина подсказок:"), length],
            [NSTextField(labelWithString: "Модель Coach:"), model],
            [NSTextField(labelWithString: "Модель Debrief:"), debrief],
            [NSTextField(labelWithString: "Прозрачность:"), opacity],
            [NSTextField(labelWithString: "Размер текста:"), font],
            [NSTextField(labelWithString: ""), compact],
            [NSTextField(labelWithString: ""), note("Язык, живой текст и эхо перезапускают распознавание (~5 с). Модели применяются со следующего запроса, контекст сессии сохраняется.\nГорячие клавиши: ⌘1 Hint · ⌥⌘2 Feedback · ⌥⌘3 Expand · ⌥⌘4 Diagram · ⌥⌘0 Stop · ⌥⌘T показать/скрыть · ⌥⌘S Send в окно.")],
        ])
        grid.column(at: 0).xPlacement = .trailing
        grid.rowSpacing = 10
        grid.columnSpacing = 10
        grid.column(at: 1).width = 440
        grid.translatesAutoresizingMaskIntoConstraints = false
        let v = NSView()
        v.addSubview(grid)
        NSLayoutConstraint.activate([
            grid.topAnchor.constraint(equalTo: v.topAnchor, constant: 20),
            grid.leadingAnchor.constraint(equalTo: v.leadingAnchor, constant: 20),
        ])
        return v
    }

    private func buildPrompts() -> NSView {
        let v = NSView(frame: NSRect(x: 0, y: 0, width: 740, height: 500))
        filePopup = NSPopUpButton(frame: NSRect(x: 16, y: 462, width: 360, height: 26))
        for f in files { filePopup.addItem(withTitle: f.0) }
        filePopup.target = self
        filePopup.action = #selector(fileChanged(_:))
        filePopup.autoresizingMask = [.minYMargin]
        v.addSubview(filePopup)

        var x: CGFloat = 740 - 16
        for (title, sel) in [("Save", #selector(saveFile)), ("Revert", #selector(revertFile)),
                             ("Reset to default", #selector(resetFile)), ("Open folder", #selector(openFolder))].reversed() {
            let b = NSButton(title: title, target: self, action: sel)
            b.bezelStyle = .rounded
            b.sizeToFit()
            x -= b.frame.width + 6
            b.frame.origin = NSPoint(x: x, y: 460)
            b.autoresizingMask = [.minXMargin, .minYMargin]
            if title == "Save" { b.keyEquivalent = "s"; b.keyEquivalentModifierMask = .command }
            v.addSubview(b)
        }

        let scroll = NSScrollView(frame: NSRect(x: 16, y: 34, width: 708, height: 420))
        scroll.autoresizingMask = [.width, .height]
        scroll.hasVerticalScroller = true
        scroll.borderType = .bezelBorder
        editor = NSTextView(frame: scroll.bounds)
        editor.isRichText = false
        editor.font = .monospacedSystemFont(ofSize: 12, weight: .regular)
        editor.isAutomaticQuoteSubstitutionEnabled = false
        editor.isAutomaticDashSubstitutionEnabled = false
        editor.isAutomaticTextReplacementEnabled = false
        editor.allowsUndo = true
        editor.autoresizingMask = [.width]
        editor.isVerticallyResizable = true
        editor.textContainer?.widthTracksTextView = true
        editor.textContainerInset = NSSize(width: 6, height: 6)
        scroll.documentView = editor
        v.addSubview(scroll)

        editorStatus = NSTextField(labelWithString: "")
        editorStatus.frame = NSRect(x: 16, y: 8, width: 708, height: 18)
        editorStatus.autoresizingMask = [.width, .maxYMargin]
        editorStatus.font = .systemFont(ofSize: 11)
        editorStatus.textColor = .secondaryLabelColor
        v.addSubview(editorStatus)
        loadFile(0)
        return v
    }

    // MARK: prompts editor

    private func path(_ rel: String) -> String { projectDir + "/" + rel }

    private var isDirty: Bool { editor != nil && editor.string != loadedText }

    private func loadFile(_ i: Int) {
        let f = files[i]
        currentFile = f.1
        var text = (try? String(contentsOfFile: path(f.1), encoding: .utf8)) ?? ""
        if text.isEmpty, let def = f.2 { text = (try? String(contentsOfFile: path(def), encoding: .utf8)) ?? "" }
        loadedText = text
        editor.string = text
        editor.undoManager?.removeAllActions()
        let hint: String
        switch f.1 {
        case "coach/prompts/context.md", "coach/prompts/system.md", "coach/knowledge/knowledge.md":
            hint = "Применяется со следующего запроса (Claude перезапустится с той же сессией)."
        case "glossary.txt": hint = "Применяется со следующей фразы. Держите коротко: Whisper читает ~800 символов."
        default: hint = "Применяется со следующего запроса. Плейсхолдеры: {length}, {length_expand}, {text}."
        }
        editorStatus.stringValue = f.1 + " — " + hint
    }

    @objc private func fileChanged(_ sender: NSPopUpButton) {
        if isDirty, !confirmDiscard() {
            filePopup.selectItem(at: files.firstIndex { $0.1 == currentFile } ?? 0)
            return
        }
        loadFile(sender.indexOfSelectedItem)
    }

    private func confirmDiscard() -> Bool {
        let a = NSAlert()
        a.messageText = "Сохранить изменения в \(currentFile)?"
        a.addButton(withTitle: "Save")
        a.addButton(withTitle: "Discard")
        a.addButton(withTitle: "Cancel")
        switch a.runModal() {
        case .alertFirstButtonReturn: saveFile(); return true
        case .alertSecondButtonReturn: return true
        default: return false
        }
    }

    @objc private func saveFile() {
        let p = path(currentFile)
        do {
            try FileManager.default.createDirectory(atPath: (p as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
            try editor.string.write(toFile: p, atomically: true, encoding: .utf8)
            loadedText = editor.string
            editorStatus.stringValue = "Saved \(currentFile) at \(DateFormatter.localizedString(from: Date(), dateStyle: .none, timeStyle: .medium))"
        } catch {
            editorStatus.stringValue = "Save failed: \(error.localizedDescription)"
        }
    }

    @objc private func revertFile() { loadFile(filePopup.indexOfSelectedItem) }

    @objc private func resetFile() {
        let f = files[filePopup.indexOfSelectedItem]
        guard let def = f.2, let text = try? String(contentsOfFile: path(def), encoding: .utf8) else {
            editorStatus.stringValue = "No default for this file."
            return
        }
        editor.string = text                    // not saved until Save
        editorStatus.stringValue = "Default loaded — press Save to apply."
    }

    @objc private func openFolder() {
        NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: path(currentFile))])
    }

    func windowShouldClose(_ sender: NSWindow) -> Bool { !isDirty || confirmDiscard() }

    // MARK: general actions

    private func value(_ p: NSPopUpButton) -> String { p.selectedItem?.representedObject as? String ?? "" }

    @objc private func langChanged(_ p: NSPopUpButton) { Prefs.language = value(p); onWorkerSettingsChanged?() }
    @objc private func previewChanged(_ p: NSPopUpButton) { Prefs.preview = value(p); onWorkerSettingsChanged?() }
    @objc private func echoChanged(_ b: NSButton) { Prefs.echoFilter = b.state == .on; onWorkerSettingsChanged?() }
    @objc private func saveChanged(_ b: NSButton) { Prefs.saveTranscripts = b.state == .on; onWorkerSettingsChanged?() }
    @objc private func micChanged(_ b: NSButton) { Prefs.micEnabled = b.state == .on; onAppearanceChanged?() }
    @objc private func vpChanged(_ b: NSButton) { Prefs.micVoiceProcessing = b.state == .on; onMicSettingsChanged?() }
    @objc private func sensChanged(_ s: NSSlider) {
        Prefs.micMinDb = -s.doubleValue.rounded()
        guard let e = NSApp.currentEvent, e.type == .leftMouseUp else { return }   // restart once, on release
        onWorkerSettingsChanged?()
    }
    @objc private func lengthChanged(_ p: NSPopUpButton) { Prefs.answerLength = value(p) }
    @objc private func modelChanged(_ p: NSPopUpButton) { Prefs.coachModel = value(p); onCoachModelsChanged?() }
    @objc private func debriefChanged(_ p: NSPopUpButton) { Prefs.debriefModel = value(p); onCoachModelsChanged?() }
    @objc private func opacityChanged(_ s: NSSlider) { Prefs.opacity = s.doubleValue; onAppearanceChanged?() }
    @objc private func fontChanged(_ s: NSSlider) { Prefs.fontSize = s.doubleValue.rounded(); onAppearanceChanged?() }
    @objc private func compactChanged(_ b: NSButton) { Prefs.compact = b.state == .on; onAppearanceChanged?() }
}
