import AppKit
import AVFoundation
import Carbon

// MARK: - Global hotkeys

private var hotkeyActions: [UInt32: () -> Void] = [:]
private var hotkeyHandlerInstalled = false

/// Registers global hotkeys; returns the names of the ones another app already owns.
func registerHotkeys(_ keys: [(name: String, keyCode: Int, mods: Int, action: () -> Void)]) -> [String] {
    if !hotkeyHandlerInstalled {
        hotkeyHandlerInstalled = true
        var spec = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        InstallEventHandler(GetApplicationEventTarget(), { _, event, _ in
            var hk = EventHotKeyID()
            GetEventParameter(event, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID),
                              nil, MemoryLayout<EventHotKeyID>.size, nil, &hk)
            let id = hk.id
            DispatchQueue.main.async { hotkeyActions[id]?() }
            return noErr
        }, 1, &spec, nil, nil)
    }
    var failed: [String] = []
    for (i, k) in keys.enumerated() {
        let id = UInt32(i + 1)
        hotkeyActions[id] = k.action
        var ref: EventHotKeyRef?
        let st = RegisterEventHotKey(UInt32(k.keyCode), UInt32(k.mods),
                                     EventHotKeyID(signature: OSType(0x5A43_4150), id: id), GetApplicationEventTarget(), 0, &ref)
        if st != noErr { failed.append(k.name) }
    }
    return failed
}

// MARK: - App log (app.log next to the project; trimmed on launch)

enum AppLog {
    static var path = ""
    private static let q = DispatchQueue(label: "zc.applog")
    static func setup(_ dir: String) {
        path = dir + "/app.log"
        if let a = try? FileManager.default.attributesOfItem(atPath: path), (a[.size] as? Int ?? 0) > 2_000_000 {
            try? FileManager.default.removeItem(atPath: path)
        }
    }
    static func write(_ msg: String) {
        let line = "[\(DateFormatter.localizedString(from: Date(), dateStyle: .none, timeStyle: .medium))] \(msg)\n"
        q.async {
            guard !path.isEmpty, let d = line.data(using: .utf8) else { return }
            if let h = FileHandle(forWritingAtPath: path) {
                h.seekToEndOfFile(); h.write(d); try? h.close()
            } else {
                FileManager.default.createFile(atPath: path, contents: d)
            }
        }
    }
}

// MARK: - App

final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    let overlay = Overlay()
    let tap = AudioTap()
    let mic = MicCapture()
    let devices = DeviceWatcher()
    let worker = LineProcess(name: "worker")
    let coach = LineProcess(name: "coach")
    let sender = Sender()
    lazy var settings = SettingsController(projectDir: projectDir)

    var statusItem: NSStatusItem!
    var source: AudioTap.Source = .zoom
    var watchTimer: Timer?
    var workerReady = false
    var lastAudioStatus = ""
    var flashUntil = Date.distantPast

    // coach state
    var coachBusy = false
    var coachSession = ""
    var coachCursor = 0            // finals[..<coachCursor] were already sent to the coach
    var loggedIn = false
    var pendingAfterStop: [String: Any]?

    lazy var projectDir: String = {
        if let d = ProcessInfo.processInfo.environment["ZC_PROJECT_DIR"] { return d }
        return Bundle.main.object(forInfoDictionaryKey: "ZCProjectDir") as? String ?? FileManager.default.currentDirectoryPath
    }()
    var python: String { projectDir + "/.venv/bin/python" }

    func applicationDidFinishLaunching(_ n: Notification) {
        signal(SIGPIPE, SIG_IGN)                  // a child dying mid-write must not kill the app
        Prefs.register()
        AppLog.setup(projectDir)
        AppLog.write("launch")
        if quitIfAlreadyRunning() { return }
        if CommandLine.arguments.contains("--system") { source = .system }
        buildMainMenu()
        setupStatusMenu()
        overlay.applyAppearance()
        overlay.micOn = Prefs.micEnabled
        overlay.panel.orderFrontRegardless()

        let failed = registerHotkeys([
            ("⌥⌘T", kVK_ANSI_T, cmdKey | optionKey, { [weak self] in self?.toggleOverlay() }),
            ("⌥⌘S", kVK_ANSI_S, cmdKey | optionKey, { [weak self] in self?.sendTranscript() }),
            ("⌘1", kVK_ANSI_1, cmdKey, { [weak self] in self?.hint() }),
            ("⌥⌘1", kVK_ANSI_1, cmdKey | optionKey, { [weak self] in self?.hint() }),
            ("⌥⌘2", kVK_ANSI_2, cmdKey | optionKey, { [weak self] in self?.feedback() }),
            ("⌥⌘3", kVK_ANSI_3, cmdKey | optionKey, { [weak self] in self?.expand() }),
            ("⌥⌘4", kVK_ANSI_4, cmdKey | optionKey, { [weak self] in self?.diagram() }),
            ("⌥⌘0", kVK_ANSI_0, cmdKey | optionKey, { [weak self] in self?.stopCoach() }),
        ])
        if !failed.isEmpty { flash("hotkeys taken by another app: " + failed.joined(separator: ", ")) }

        for (b, sel) in [(overlay.hintButton, #selector(hint)), (overlay.expandButton, #selector(expand)),
                         (overlay.feedbackButton, #selector(feedback)), (overlay.diagramButton, #selector(diagram)),
                         (overlay.stopButton, #selector(stopCoach)),
                         (overlay.loginButton, #selector(login)), (overlay.settingsButton, #selector(openSettings))] {
            b.target = self
            b.action = sel
        }
        overlay.onAsk = { [weak self] q in self?.askCoach("ask", text: q) }

        settings.onWorkerSettingsChanged = { [weak self] in self?.restartWorker() }
        settings.onLanguageChanged = { [weak self] in
            self?.restartWorker()
            self?.restartCoach()               // coach.py picks its default prompts by language
            self?.overlay.applyLanguage()
            self?.updateClaudeIndicator()
        }
        settings.onCoachModelsChanged = { [weak self] in
            self?.coach.writeJSON(["cmd": "set", "model": Prefs.coachModel, "debrief_model": Prefs.debriefModel])
            self?.updateClaudeIndicator()
        }
        settings.onAppearanceChanged = { [weak self] in self?.applyAppearanceAndMic() }
        settings.onMicSettingsChanged = { [weak self] in
            guard let self else { return }
            self.mic.stop()
            if Prefs.micEnabled && self.workerReady { self.startMic() }
        }

        tap.onSamples = { [weak self] d in self?.worker.writeFrame(channel: 0, d) }
        tap.onStatus = { [weak self] s in DispatchQueue.main.async { self?.lastAudioStatus = s; self?.showStatus() } }
        mic.onSamples = { [weak self] d in self?.worker.writeFrame(channel: 1, d) }
        mic.onLevels = { lv in
            AppLog.write("mic channel levels (dBFS, first 4 s): " + lv.map { String(format: "%.0f", $0) }.joined(separator: " "))
        }
        devices.onOutputChange = { [weak self] in
            guard let self, self.workerReady else { return }
            self.restartTap()
            self.flash("audio output changed — capture restarted")
        }
        devices.onInputChange = { [weak self] in
            guard let self, self.workerReady, Prefs.micEnabled else { return }
            self.startMic()
        }
        devices.start(engine: mic.engine)

        worker.onEvent = { [weak self] e in self?.handleWorker(e) }
        worker.onState = { [weak self] s in AppLog.write(s); self?.workerReady = false; self?.flash(s, seconds: 6) }
        worker.onLaunch = { [weak self] in self?.workerReady = false }
        coach.onEvent = { [weak self] e in self?.handleCoach(e) }
        coach.onState = { [weak self] s in
            AppLog.write(s)
            self?.coachBusy = false
            self?.overlay.setBusy(false)
            self?.flash(s, seconds: 6)
        }
        coach.onLaunch = { [weak self] in
            // a restarted coach starts a fresh Claude session: resend the whole transcript next time
            self?.coachCursor = 0
            self?.coachBusy = false
            self?.overlay.setBusy(false)
        }

        // Local automation (Stream Deck, Shortcuts, tests): post "local.interviewcopilot.command" with
        // object "hint" | "expand" | "feedback" | "stop" | "debrief" | "toggle".
        DistributedNotificationCenter.default().addObserver(forName: Notification.Name("local.interviewcopilot.command"),
                                                            object: nil, queue: .main) { [weak self] n in
            switch n.object as? String {
            case "hint": self?.hint()
            case "expand": self?.expand()
            case "feedback": self?.feedback()
            case "diagram": self?.diagram()
            case "stop": self?.stopCoach()
            case "debrief": self?.debrief()
            case "toggle": self?.toggleOverlay()
            case let cmd? where self?.demoScript != nil: self?.demoCommand(cmd)
            default: break
            }
        }
        // If the children never answer, the usual cause is macOS waiting on a privacy prompt
        // (the project lives in ~/Desktop, and every ad-hoc rebuild resets that permission).
        DispatchQueue.main.asyncAfter(deadline: .now() + 20) { [weak self] in
            guard let self, !self.workerReady || !self.coachAnswered else { return }
            AppLog.write("children silent after 20 s (worker ready: \(self.workerReady), coach: \(self.coachAnswered))")
            self.overlay.setBanner(L("Распознавание/коуч не стартуют. Скорее всего macOS ждёт разрешения: найдите окно «Interview Copilot would like to access files in your Desktop folder» и нажмите Allow (или System Settings → Privacy & Security → Files and Folders → Interview Copilot → Desktop). Чтобы это не повторялось после пересборки, запустите ./make-signing-cert.sh.", "Speech recognition / coach are not starting. macOS is probably waiting for a permission: find the «Interview Copilot would like to access files in your … folder» window and click Allow (or System Settings → Privacy & Security → Files and Folders → Interview Copilot). Run ./make-signing-cert.sh so this does not come back after rebuilds."))
        }
        do { try worker.start(workerSpec()) } catch { overlay.setStatus("⚠︎ \(error.localizedDescription)") }
        do { try coach.start(coachSpec()) } catch { overlay.setBanner("⚠︎ \(error.localizedDescription)") }
        updateClaudeIndicator()
    }

    func applicationWillTerminate(_ n: Notification) {
        tap.stop()
        mic.stop()
        worker.stop()
        coach.stop()
    }

    private func quitIfAlreadyRunning() -> Bool {
        let me = ProcessInfo.processInfo.processIdentifier
        let others = NSRunningApplication.runningApplications(withBundleIdentifier: Bundle.main.bundleIdentifier ?? "")
            .filter { $0.processIdentifier != me }
        guard !others.isEmpty else { return false }
        let a = NSAlert()
        a.messageText = L("Interview Copilot уже запущен", "Interview Copilot is already running")
        a.informativeText = L("Его окно поверх экрана; меню — «CC» в строке меню.", "Its window floats on top of the screen; the menu is «CC» in the menu bar.")
        a.runModal()
        NSApp.terminate(nil)
        return true
    }

    /// Demo-only commands for README screenshots: "settings", "snapshot:<png>", "snapshot-settings:<png>".
    private func demoCommand(_ cmd: String) {
        let log: (String?) -> Void = { AppLog.write("snapshot: \($0 ?? "saved")") }
        if cmd == "settings" {
            openSettings()
        } else if cmd.hasPrefix("split:"), let h = Double(cmd.dropFirst("split:".count)) {   // split:150 (points)
            overlay.setTranscriptHeight(h)
        } else if cmd.hasPrefix("size:") {                      // size:680x760 (points)
            let wh = cmd.dropFirst("size:".count).split(separator: "x").compactMap { Double($0) }
            if wh.count == 2 {
                var f = overlay.panel.frame
                f.origin.y += f.height - wh[1]
                f.size = NSSize(width: wh[0], height: wh[1])
                overlay.panel.setFrame(f, display: true)
            }
        } else if cmd.hasPrefix("snapshot:"), let root = overlay.panel.contentView {
            Snapshot.save(root, to: String(cmd.dropFirst("snapshot:".count)), cornerRadius: 12, backdrop: true, done: log)
        } else if cmd.hasPrefix("snapshot-settings:"),
                  let root = NSApp.windows.first(where: { $0.isVisible && $0.title.hasSuffix("Settings") })?.contentView {
            Snapshot.save(root, to: String(cmd.dropFirst("snapshot-settings:".count)), done: log)
        }
    }

    /// IC_DEMO=<script.txt>: play a scripted conversation (demo/demo_worker.py) instead of capturing audio.
    var demoScript: String? { ProcessInfo.processInfo.environment["IC_DEMO"] }

    private func workerSpec() -> LineProcess.Spec {
        if let demo = demoScript {
            return .init(python: python, script: projectDir + "/demo/demo_worker.py", args: [demo], cwd: projectDir,
                         log: projectDir + "/worker.log")
        }
        var args = ["--language", Prefs.language, "--preview", Prefs.preview,
                    "--mic-min-db", String(format: "%.0f", Prefs.micMinDb)]
        if !Prefs.echoFilter { args.append("--no-echo-filter") }
        if Prefs.saveTranscripts { args += ["--transcripts", projectDir + "/transcripts"] }
        if let extra = ProcessInfo.processInfo.environment["ZC_WORKER_ARGS"] {
            args += extra.split(separator: " ").map { String($0) == "''" ? "" : String($0) }
        }
        return .init(python: python, script: projectDir + "/worker.py", args: args, cwd: projectDir, log: projectDir + "/worker.log")
    }

    private func coachSpec() -> LineProcess.Spec {
        var args = ["--model", Prefs.coachModel, "--debrief-model", Prefs.debriefModel,
                    "--lang", Prefs.language == "en" ? "en" : "ru"]
        if let extra = ProcessInfo.processInfo.environment["ZC_COACH_ARGS"] {
            args += extra.split(separator: " ").map(String.init)
        }
        return .init(python: python, script: projectDir + "/coach.py", args: args, cwd: projectDir, log: projectDir + "/coach.log")
    }

    private func applyAppearanceAndMic() {
        overlay.applyAppearance()
        overlay.micOn = Prefs.micEnabled
        if Prefs.micEnabled { if workerReady && !mic.isRunning { startMic() } } else { mic.stop() }
    }

    // MARK: STT worker

    @objc func restartWorker() {
        workerReady = false
        tap.stop()
        mic.stop()
        watchTimer?.invalidate()
        overlay.setPartial(.them, "")
        overlay.setPartial(.me, "")
        overlay.setStatus("restarting speech recognition…")
        worker.restart(workerSpec())
    }

    private func handleWorker(_ e: [String: Any]) {
        let text = e["text"] as? String ?? ""
        let sp = Speaker(rawValue: e["speaker"] as? String ?? "them") ?? .them
        switch e["type"] as? String {
        case "status":
            let msg = e["msg"] as? String ?? ""
            if msg == "listening" {
                if !workerReady {
                    workerReady = true
                    if demoScript == nil { startCapture() }
                }
            } else {
                overlay.setStatus(msg)
            }
        case "partial": overlay.setPartial(sp, text)
        case "final": overlay.addFinal(sp, text)
        case "activity": overlay.setActivity(them: e["them"] as? Bool ?? false, me: e["me"] as? Bool ?? false)
        case "error": flash("⚠︎ " + text + (e["msg"] as? String ?? ""), seconds: 10)
        default: break
        }
    }

    private func startCapture() {
        restartTap()
        if Prefs.micEnabled { startMic() }
        watchTimer?.invalidate()
        // Zoom creates/replaces its audio processes when a meeting starts, so keep checking.
        watchTimer = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] _ in
            guard let self, self.workerReady else { return }
            if self.tap.needsRestart(for: self.source) { self.restartTap() }
        }
    }

    private func restartTap() {
        do { try tap.start(source: source) } catch {
            lastAudioStatus = "audio capture error: \(error)"
            showStatus()
        }
    }

    private func startMic() {
        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .denied, .restricted:
            overlay.setBanner(L("Нет доступа к микрофону: System Settings → Privacy & Security → Microphone → Interview Copilot.", "No microphone access: System Settings → Privacy & Security → Microphone → Interview Copilot."))
            return
        default: break
        }
        AppLog.write("mic: requesting access (status \(AVCaptureDevice.authorizationStatus(for: .audio).rawValue))")
        AVCaptureDevice.requestAccess(for: .audio) { ok in
            AppLog.write("mic: access \(ok ? "granted" : "denied")")
            DispatchQueue.main.async {
                guard ok else {
                    self.overlay.setBanner(L("Нет доступа к микрофону: System Settings → Privacy & Security → Microphone → Interview Copilot.", "No microphone access: System Settings → Privacy & Security → Microphone → Interview Copilot."))
                    return
                }
                do {
                    self.mic.voiceProcessing = Prefs.micVoiceProcessing
                    try self.mic.start()
                    let f = self.mic.engine.inputNode.outputFormat(forBus: 0)
                    AppLog.write("mic started: \(Int(f.sampleRate)) Hz, \(f.channelCount) ch, voice processing \(self.mic.voiceProcessingActive ? "ON" : "off")"
                                 + (self.mic.lastVPError.isEmpty ? "" : " (VP failed: \(self.mic.lastVPError))"))
                    if Prefs.micVoiceProcessing && !self.mic.voiceProcessingActive && !self.vpRetried {
                        self.vpRetried = true            // VP init often fails right after launch: retry once
                        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { self.startMic() }
                    }
                    self.showStatus()
                } catch {
                    AppLog.write("mic start failed (voice processing \(Prefs.micVoiceProcessing)): \(error)")
                    self.flash("mic error: \(error)")
                }
            }
        }
    }

    // MARK: Coach

    private func updateClaudeIndicator(_ subscription: String = "") {
        let model = Prefs.modelLabel(Prefs.coachModel)
        overlay.setClaude(loggedIn ? "● \(model)" : L("● Claude: нет входа", "● Claude: not logged in"), loggedIn: loggedIn)
    }

    var coachAnswered = false
    var tokenTipShown = false
    var vpRetried = false

    private func handleCoach(_ e: [String: Any]) {
        coachAnswered = true
        if let t = e["type"] as? String, t != "delta" { AppLog.write("coach → \(t) \(e["mode"] ?? e["msg"] ?? "")") }
        switch e["type"] as? String {
        case "auth":
            loggedIn = e["loggedIn"] as? Bool ?? false
            let err = e["error"] as? String ?? ""
            updateClaudeIndicator()
            if loggedIn {
                overlay.setBanner("")
                if (e["subscription"] as? String) != "token" && !tokenTipShown {
                    tokenTipShown = true
                    flash(L("Совет: CC → Login to Claude / create dedicated token — тогда Claude перестанет выкидывать", "Tip: CC → Login to Claude / create dedicated token, and Claude will stop logging you out"), seconds: 10)
                }
            } else {
                overlay.setBanner(err.isEmpty ? L("Claude Code не залогинен — нажмите «Login to Claude» вверху.", "Claude Code is not logged in: click «Login to Claude» at the top.") : "⚠︎ " + err)
            }
        case "ready":
            coachSession = e["session"] as? String ?? ""
        case "warning":
            flash("⚠︎ " + (e["msg"] as? String ?? ""), seconds: 10)
        case "start":
            coachBusy = true
            overlay.setBusy(true)
        case "delta":
            overlay.coachAppend(e["text"] as? String ?? "")
        case "done":
            coachBusy = false
            overlay.setBusy(false)
            let first = (e["first_ms"] as? Int ?? 0), total = (e["total_ms"] as? Int ?? 0)
            var extra = ""
            if let path = e["path"] as? String {
                extra = L("\n\nСохранено: \(path)", "\n\nSaved: \(path)")
                NSWorkspace.shared.open(URL(fileURLWithPath: path))
            }
            overlay.coachFinish(state: "done", meta: String(format: L("%.1f s до первого слова · %.1f s всего", "%.1f s to first word · %.1f s total"), Double(first) / 1000, Double(total) / 1000), extra: extra)
            runPendingAfterStop()
        case "stopped":
            coachBusy = false
            overlay.setBusy(false)
            overlay.coachFinish(state: "stopped", meta: "")
            runPendingAfterStop()
        case "error":
            coachBusy = false
            overlay.setBusy(false)
            let msg = e["msg"] as? String ?? "error"
            overlay.coachFinish(state: "error", meta: msg)
            if e["auth"] as? Bool == true {
                loggedIn = false
                updateClaudeIndicator()
            }
            runPendingAfterStop()
        default: break
        }
    }

    private func runPendingAfterStop() {
        guard let req = pendingAfterStop else { return }
        pendingAfterStop = nil
        sendCoach(req)
    }

    private func askCoach(_ cmd: String, text: String = "") {
        guard coach.isRunning else {
            flash("coach is not running — menu CC → Restart coach")
            return
        }
        guard loggedIn else {
            overlay.setBanner(L("Claude Code не залогинен — нажмите «Login to Claude» вверху.", "Claude Code is not logged in: click «Login to Claude» at the top."))
            return
        }
        var req: [String: Any] = ["cmd": cmd, "length": Prefs.answerLength]
        if cmd == "debrief" {
            req["all"] = overlay.labelled(0..<overlay.finalsCount)
        } else {
            req["text"] = text
        }
        if coachBusy {
            // pressing a button while an answer streams = replace it with the new request
            AppLog.write("\(cmd) while busy → stop current answer, then \(cmd)")
            pendingAfterStop = req
            coach.writeJSON(["cmd": "stop"])
            return
        }
        sendCoach(req)
    }

    private func sendCoach(_ base: [String: Any]) {
        var req = base
        let cmd = req["cmd"] as? String ?? ""
        AppLog.write("send \(cmd) (cursor \(coachCursor) of \(overlay.finalsCount))")
        if cmd != "debrief" {
            let n = overlay.finalsCount
            req["new"] = overlay.labelled(min(coachCursor, n)..<n)
            req["current"] = overlay.currentLines()
            coachCursor = n
        }
        let question = cmd == "ask" ? (req["text"] as? String ?? "") : (cmd == "feedback" || cmd == "debrief" ? "" : overlay.lastQuestion())
        overlay.coachStart(mode: cmd, question: question)
        coachBusy = true
        overlay.setBusy(true)
        coach.writeJSON(req)
    }

    @objc func hint() { askCoach("hint") }
    @objc func expand() { askCoach("expand") }
    @objc func feedback() { askCoach("feedback") }
    @objc func diagram() { askCoach("diagram") }
    @objc func debrief() {
        guard overlay.finalsCount > 0 else {
            flash(L("транскрипт пуст — нечего разбирать", "transcript is empty: nothing to review"))
            return
        }
        askCoach("debrief")
    }
    @objc func stopCoach() {
        pendingAfterStop = nil
        if coachBusy { coach.writeJSON(["cmd": "stop"]) }
    }
    @objc func login() {
        coach.writeJSON(["cmd": "login"])
        overlay.setBanner(L("Открыл Terminal: `claude setup-token` создаст отдельный токен Interview Copilot (≈1 год). Подтвердите вход в браузере — токен сохранится в Keychain сам, окно обновится.", "Opened Terminal: `claude setup-token` creates a dedicated Interview Copilot token (≈1 year). Confirm the login in the browser; the token is saved to Keychain and this window updates by itself."))
    }

    @objc func newMock() {
        let a = NSAlert()
        a.messageText = L("Начать новый mock?", "Start a new mock?")
        a.informativeText = L("Транскрипт и ответы коуча очистятся (файлы в transcripts/ и sessions/ остаются). Сделать Debrief текущего mock сначала?", "The transcript and coach answers will be cleared (files in transcripts/ and sessions/ stay). Run a Debrief of the current mock first?")
        a.addButton(withTitle: L("Новый mock", "New mock"))
        a.addButton(withTitle: L("Отмена", "Cancel"))
        NSApp.activate(ignoringOtherApps: true)
        guard a.runModal() == .alertFirstButtonReturn else { return }
        stopCoach()
        overlay.clearTranscript()
        overlay.clearCards()
        coachCursor = 0
        coach.writeJSON(["cmd": "new_session"])
        worker.writeControl(["cmd": "new_transcript"])
        flash(L("новый mock", "new mock"))
    }

    @objc func restartCoach() {
        coach.restart(coachSpec())
        flash("coach restarted")
    }

    @objc func copyResume() {
        guard !coachSession.isEmpty else {
            flash(L("сессии пока нет", "no session yet"))
            return
        }
        let cmd = "cd '\(projectDir)/coach' && claude --resume \(coachSession)"
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(cmd, forType: .string)
        flash(L("скопировано: \(cmd)", "copied: \(cmd)"))
    }

    // MARK: Menus

    private func buildMainMenu() {
        // Accessory apps still need an Edit menu, or ⌘C / ⌘V / ⌘A don't work in text fields.
        let main = NSMenu()
        let appItem = NSMenuItem()
        let appMenu = NSMenu()
        appMenu.addItem(withTitle: "Settings…", action: #selector(openSettings), keyEquivalent: ",").target = self
        appMenu.addItem(.separator())
        appMenu.addItem(withTitle: "Quit Interview Copilot", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        appItem.submenu = appMenu
        main.addItem(appItem)
        let editItem = NSMenuItem()
        let edit = NSMenu(title: "Edit")
        edit.addItem(withTitle: "Undo", action: Selector(("undo:")), keyEquivalent: "z")
        edit.addItem(withTitle: "Redo", action: Selector(("redo:")), keyEquivalent: "Z")
        edit.addItem(.separator())
        edit.addItem(withTitle: "Cut", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        edit.addItem(withTitle: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        edit.addItem(withTitle: "Paste", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        edit.addItem(withTitle: "Select All", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        editItem.submenu = edit
        main.addItem(editItem)
        NSApp.mainMenu = main
    }

    private func setupStatusMenu() {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        statusItem.button?.title = "CC"
        let m = NSMenu()
        func add(_ title: String, _ sel: Selector, tag: Int = 0) {
            let i = m.addItem(withTitle: title, action: sel, keyEquivalent: "")
            i.target = self
            i.tag = tag
        }
        add("Show / Hide  (⌥⌘T)", #selector(toggleOverlay))
        m.addItem(.separator())
        add("Hint  (⌘1)", #selector(hint))
        add("Expand  (⌥⌘3)", #selector(expand))
        add("Feedback  (⌥⌘2)", #selector(feedback))
        add(L("Diagram — схема архитектуры  (⌥⌘4)", "Diagram: architecture  (⌥⌘4)"), #selector(diagram))
        add("Stop answer  (⌥⌘0)", #selector(stopCoach))
        add(L("Debrief — разбор mock (Opus)", "Debrief: review the mock (Opus)"), #selector(debrief))
        add("New mock…", #selector(newMock))
        add("Copy `claude --resume` for this mock", #selector(copyResume))
        add("Login to Claude / create dedicated token…", #selector(login))
        m.addItem(.separator())
        add("Settings & prompts…", #selector(openSettings))
        add("Source: Zoom app only", #selector(useZoom), tag: 1)
        add("Source: All system audio (Google Meet, Teams, browser)", #selector(useSystem), tag: 2)
        add(L("Microphone («Я»)", "Microphone («Me»)"), #selector(toggleMic), tag: 5)
        add("Click-through", #selector(toggleClickThrough), tag: 3)
        add("Compact (Coach only)", #selector(toggleCompact), tag: 6)
        m.addItem(.separator())
        add("Pick window for Send…", #selector(pickTarget))
        add("Send transcript to window  (⌥⌘S)", #selector(sendTranscript))
        m.addItem(.separator())
        add("Clear transcript", #selector(clear))
        add("Open sessions folder", #selector(openSessions))
        add("Open transcripts folder", #selector(openTranscripts))
        add("Restart speech recognition", #selector(restartWorker))
        add("Restart coach", #selector(restartCoach))
        m.addItem(.separator())
        add("Quit", #selector(quit))
        m.delegate = self
        statusItem.menu = m
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.item(withTag: 1)?.state = source == .zoom ? .on : .off
        menu.item(withTag: 2)?.state = source == .system ? .on : .off
        menu.item(withTag: 3)?.state = overlay.panel.ignoresMouseEvents ? .on : .off
        menu.item(withTag: 5)?.state = Prefs.micEnabled ? .on : .off
        menu.item(withTag: 6)?.state = Prefs.compact ? .on : .off
    }

    @objc func openSettings() { settings.show() }
    @objc func toggleOverlay() {
        if overlay.panel.isVisible { overlay.panel.orderOut(nil) } else { overlay.panel.orderFrontRegardless() }
    }
    @objc func useZoom() { source = .zoom; if workerReady { restartTap() } }
    @objc func useSystem() { source = .system; if workerReady { restartTap() } }
    @objc func toggleMic() {
        Prefs.micEnabled.toggle()
        applyAppearanceAndMic()
    }
    @objc func toggleCompact() {
        Prefs.compact.toggle()
        overlay.applyAppearance()
    }
    @objc func toggleClickThrough() {
        overlay.panel.ignoresMouseEvents.toggle()
        if overlay.panel.ignoresMouseEvents { flash(L("click-through on — выключить: меню CC → Click-through", "click-through on: turn it off in CC → Click-through")) }
    }
    @objc func clear() { overlay.clearTranscript(); coachCursor = 0 }
    @objc func openSessions() { openFolder("sessions") }
    @objc func openTranscripts() { openFolder("transcripts") }
    private func openFolder(_ name: String) {
        let p = projectDir + "/" + name
        try? FileManager.default.createDirectory(atPath: p, withIntermediateDirectories: true)
        NSWorkspace.shared.open(URL(fileURLWithPath: p))
    }
    @objc func quit() { NSApp.terminate(nil) }

    // MARK: Status line

    func showStatus() {
        guard Date() >= flashUntil else { return }
        var s = lastAudioStatus.isEmpty ? "starting…" : lastAudioStatus
        if Prefs.micEnabled && mic.isRunning { s += " + mic" }
        if sender.hasTarget { s += "  →  " + sender.targetName }
        overlay.setStatus(s)
    }

    private func flash(_ msg: String, seconds: Double = 3) {
        flashUntil = Date().addingTimeInterval(seconds)
        overlay.setStatus(msg)
        DispatchQueue.main.asyncAfter(deadline: .now() + seconds + 0.05) { [weak self] in self?.showStatus() }
    }

    // MARK: Paste-to-window

    @objc func pickTarget() {
        sender.ensureTrusted()
        var n = 3
        func tick() {
            if n == 0 {
                if self.sender.captureFrontmost() {
                    self.flash("target: " + self.sender.targetName)
                } else {
                    self.flash("no target — focus the window, then pick again")
                }
                return
            }
            self.flash("focus the target window… \(n)", seconds: 1.1)
            n -= 1
            DispatchQueue.main.asyncAfter(deadline: .now() + 1) { tick() }
        }
        tick()
    }

    @objc func sendTranscript() {
        guard sender.hasTarget else {
            flash("menu CC → Pick window for Send… first")
            return
        }
        let (body, upTo) = overlay.unsentForWindow()
        guard !body.isEmpty else {
            flash("nothing new to send")
            return
        }
        let prefix = ((try? String(contentsOfFile: projectDir + "/send_prefix.txt", encoding: .utf8))
            ?? (try? String(contentsOfFile: projectDir + "/coach/defaults/send_prefix.txt", encoding: .utf8)))?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let text = prefix.isEmpty ? body : prefix + "\n\n" + body
        sender.send(text) { [weak self] err in
            guard let self else { return }
            if let err {
                self.flash(err, seconds: 5)
            } else {
                self.overlay.markSentToWindow(upTo: upTo)
                self.flash("sent to " + self.sender.targetName)
            }
        }
    }
}

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.setActivationPolicy(.accessory)
app.run()
