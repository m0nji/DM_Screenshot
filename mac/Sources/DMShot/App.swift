import AppKit
import Combine
import SwiftUI
import UniformTypeIdentifiers

final class AppDelegate: NSObject, NSApplicationDelegate, NSWindowDelegate {
    private let model = EditorModel()
    private lazy var history = HistoryStore(limit: appSettings.effectiveHistoryLimit)
    private lazy var persistence = DocumentPersistence(model: model, history: history)
    private let imageImports = ImageImportSession()
    private var preparingQuit = false
    private let captureGate = CaptureRequestGate()
    private let overlay = OverlayController()
    private let shortcutStore = ShortcutStore()
    private let appSettings = AppSettingsStore()
    let updater = Updater()
    private var hotkeys: HotkeyManager?
    private var statusItem: NSStatusItem?
    private var editorWindow: NSWindow?
    private var settingsWindow: NSWindow?
    private var cancellables: Set<AnyCancellable> = []

    private var fullMenuItem: NSMenuItem?
    private var areaMenuItem: NSMenuItem?
    private var repeatAreaMenuItem: NSMenuItem?
    private var openMenuItem: NSMenuItem?
    private var settingsMenuItem: NSMenuItem?
    private var quitMenuItem: NSMenuItem?

    // Active update hint (spec 2026-07-05): first menu item + accent dot on the
    // status icon while an update is available / ready to install.
    private var updateMenuItem: NSMenuItem?
    private var updateMenuSeparator: NSMenuItem?
    private var updateBadgeView: NSView?
    private var updateHintVersion: String?

    private let recorder = VideoRecorder()
    private var recordingControl: RecordingControlWindow?
    private var recordingFrame: RecordingRegionFrame?
    private var previewWindow: VideoPreviewWindow?
    private var gifViewer: GIFViewerWindow?
    private var videoFullMenuItem: NSMenuItem?
    private var videoAreaMenuItem: NSMenuItem?
    private var captureTextMenuItem: NSMenuItem?
    private var quickEditOverlay: QuickEditOverlay?
    private var lastCaptureScreenFrame: CGRect?
    /// Self-timer (Settings → Capture) shared by every screenshot entry point.
    private let selfTimer = SelfTimerController()
    /// Area of the last area screenshot, for "Repeat last area". In memory only.
    private var lastArea: LastCaptureArea?
    /// Auto-save encodes and writes off the main thread, one capture at a time; quit drains it.
    private let autoSaveQueue = DispatchQueue(label: "DMShot.autoSave", qos: .utility)
    /// One alert per failure streak: a broken folder must not stack an alert per capture.
    private var autoSaveFailureShown = false
    /// History entry `lastCaptureScreenFrame` belongs to — a pin only reuses the
    /// on-screen position while that capture is still the one being edited.
    private var lastCaptureEntryID: String?
    /// Open pinned screenshots (not persisted; they go away with the app).
    private var pins: [PinWindow] = []

    func applicationDidFinishLaunching(_ notification: Notification) {
        // Seed the shared localizer from the persisted setting before building
        // AppKit menus, then rebuild menu + window titles live on changes.
        Localizer.shared.language = appSettings.language
        // Allow cursor changes while the app is inactive — the capture overlay
        // and Quick-Edit are non-activating panels (see BackgroundCursor.swift).
        BackgroundCursor.enable()
        setupStatusItem()
        // The editor's ⌘C / ⌘S / ⌘Z / ⇧⌘Z / ⌫ live in the menu bar; without a
        // main menu they carried no key equivalent and did nothing.
        MainMenuBuilder.install(into: NSApp)
        setupHotkeys()
        setupPersistence()
        Localizer.shared.$language
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in
                self?.updateMenuTitles()
                MainMenuBuilder.install(into: NSApp)  // language switching is live
                self?.settingsWindow?.title = tr(.settingsTitle)
            }
            .store(in: &cancellables)
        appSettings.$appDesign
            .receive(on: RunLoop.main)
            .sink { [weak self] design in
                self?.applyDesignToWindows(design)
            }
            .store(in: &cancellables)
        overlay.onComplete = { [weak self] image, frame in
            self?.captureGate.finish()
            self?.deliver(image, at: frame)
        }
        overlay.onCancel = { [weak self] in self?.captureGate.finish() }
        overlay.onArea = { [weak self] area in self?.lastArea = area }
        selfTimer.installCancelKey = { [weak self] action in
            // kVK_Escape without modifiers, only while the countdown runs.
            guard let hk = self?.hotkeys, let id = hk.registerID(keyCode: 0x35, modifiers: 0, action: action)
            else { return {} }
            return { hk.unregister(id) }
        }
        showEditor()
        updater.start()
        // Active update hint (badge + menu item) and the update prompt, both driven
        // by the updater state.
        updater.$state
            .receive(on: RunLoop.main)
            .sink { [weak self] state in self?.handleUpdateState(state) }
            .store(in: &cancellables)
        // Register with ScreenCaptureKit so the app appears in the Screen Recording
        // list and (if needed) prompts on first launch.
        Task { await ScreenCapture.registerForScreenRecording() }
    }

    // MARK: - Setup

    private func makeStatusItemIcon() -> NSImage {
        let size = NSSize(width: 22, height: 18)
        let image = NSImage(size: size, flipped: false) { _ in
            let markColor = NSColor.black
            markColor.setStroke()

            let corners = NSBezierPath()
            corners.lineWidth = 2.2
            corners.lineCapStyle = .round
            corners.lineJoinStyle = .round
            corners.move(to: NSPoint(x: 6.4, y: 15.1))
            corners.line(to: NSPoint(x: 3.1, y: 15.1))
            corners.line(to: NSPoint(x: 3.1, y: 11.8))
            corners.move(to: NSPoint(x: 15.6, y: 15.1))
            corners.line(to: NSPoint(x: 18.9, y: 15.1))
            corners.line(to: NSPoint(x: 18.9, y: 11.8))
            corners.move(to: NSPoint(x: 3.1, y: 6.2))
            corners.line(to: NSPoint(x: 3.1, y: 2.9))
            corners.line(to: NSPoint(x: 6.4, y: 2.9))
            corners.move(to: NSPoint(x: 18.9, y: 6.2))
            corners.line(to: NSPoint(x: 18.9, y: 2.9))
            corners.line(to: NSPoint(x: 15.6, y: 2.9))
            corners.stroke()

            func addHex(to path: NSBezierPath, center: NSPoint, radius: CGFloat) {
                for index in 0..<6 {
                    let angle = CGFloat.pi / 2 + CGFloat(index) * CGFloat.pi / 3
                    let point = NSPoint(
                        x: center.x + cos(angle) * radius,
                        y: center.y + sin(angle) * radius
                    )
                    index == 0 ? path.move(to: point) : path.line(to: point)
                }
                path.close()
            }

            markColor.setFill()
            let aperture = NSBezierPath()
            aperture.windingRule = .evenOdd
            let center = NSPoint(x: 11, y: 9)
            addHex(to: aperture, center: center, radius: 4.15)
            addHex(to: aperture, center: center, radius: 1.55)
            aperture.fill()
            return true
        }
        image.isTemplate = true
        image.accessibilityDescription = "DM Screenshot"
        return image
    }

    private func setupStatusItem() {
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        if let button = item.button {
            button.image = makeStatusItemIcon()
            button.imagePosition = .imageOnly
        }
        let menu = NSMenu()
        let fullItem = NSMenuItem(title: tr(.menuNewFullScreen), action: #selector(captureFull), keyEquivalent: "")
        let areaItem = NSMenuItem(title: tr(.menuNewSelection), action: #selector(captureArea), keyEquivalent: "")
        let repeatItem = NSMenuItem(title: tr(.menuRepeatArea), action: #selector(captureRepeatArea), keyEquivalent: "")
        menu.addItem(fullItem)
        menu.addItem(areaItem)
        menu.addItem(repeatItem)
        fullMenuItem = fullItem
        areaMenuItem = areaItem
        repeatAreaMenuItem = repeatItem
        let videoFullItem = NSMenuItem(title: tr(.menuNewVideoFull), action: #selector(captureVideoFull), keyEquivalent: "")
        let videoAreaItem = NSMenuItem(title: tr(.menuNewVideoSelection), action: #selector(captureVideoArea), keyEquivalent: "")
        menu.addItem(videoFullItem)
        menu.addItem(videoAreaItem)
        videoFullMenuItem = videoFullItem
        videoAreaMenuItem = videoAreaItem
        let textItem = NSMenuItem(title: tr(.menuCaptureText), action: #selector(captureText), keyEquivalent: "")
        menu.addItem(textItem)
        captureTextMenuItem = textItem
        menu.addItem(.separator())
        let openItem = NSMenuItem(title: tr(.menuOpenWindow), action: #selector(showEditor), keyEquivalent: "")
        let settingsItem = NSMenuItem(title: tr(.menuSettings), action: #selector(openSettings), keyEquivalent: "")
        menu.addItem(openItem)
        menu.addItem(settingsItem)
        openMenuItem = openItem
        settingsMenuItem = settingsItem
        menu.addItem(.separator())
        let quitItem = NSMenuItem(title: tr(.menuQuit), action: #selector(NSApplication.terminate(_:)), keyEquivalent: "")
        menu.addItem(quitItem)
        quitMenuItem = quitItem
        item.menu = menu
        statusItem = item
    }

    private func setupHotkeys() {
        shortcutStore.onChange = { [weak self] in self?.applyShortcuts() }
        applyShortcuts()
    }

    private func applyShortcuts() {
        let hk = hotkeys ?? HotkeyManager()
        hotkeys = hk
        hk.unregisterAll()
        var failure: ShortcutAction?
        for action in ShortcutAction.allCases {
            let s = shortcutStore.shortcuts[action] ?? action.defaultShortcut
            let ok = hk.register(keyCode: s.keyCode, modifiers: s.carbonModifiers) { [weak self] in
                self?.handle(action)
            }
            if !ok && failure == nil { failure = action }
        }
        shortcutStore.registrationFailure = failure
        updateMenuTitles()
    }

    private func handle(_ action: ShortcutAction) {
        switch action {
        case .fullScreen: captureFull()
        case .areaSelection: captureArea()
        case .repeatLastArea: captureRepeatArea()
        case .videoFullScreen: captureVideoFull()
        case .videoAreaSelection: captureVideoArea()
        case .captureText: captureText()
        }
    }

    private func updateMenuTitles() {
        let full = shortcutStore.shortcuts[.fullScreen] ?? ShortcutAction.fullScreen.defaultShortcut
        let area = shortcutStore.shortcuts[.areaSelection] ?? ShortcutAction.areaSelection.defaultShortcut
        fullMenuItem?.title = "\(tr(.menuNewFullScreen))  (\(full.display))"
        areaMenuItem?.title = "\(tr(.menuNewSelection))  (\(area.display))"
        let repeatArea = shortcutStore.shortcuts[.repeatLastArea] ?? ShortcutAction.repeatLastArea.defaultShortcut
        repeatAreaMenuItem?.title = "\(tr(.menuRepeatArea))  (\(repeatArea.display))"
        let vFull = shortcutStore.shortcuts[.videoFullScreen] ?? ShortcutAction.videoFullScreen.defaultShortcut
        let vArea = shortcutStore.shortcuts[.videoAreaSelection] ?? ShortcutAction.videoAreaSelection.defaultShortcut
        videoFullMenuItem?.title = "\(tr(.menuNewVideoFull))  (\(vFull.display))"
        videoAreaMenuItem?.title = "\(tr(.menuNewVideoSelection))  (\(vArea.display))"
        let text = shortcutStore.shortcuts[.captureText] ?? ShortcutAction.captureText.defaultShortcut
        captureTextMenuItem?.title = "\(tr(.menuCaptureText))  (\(text.display))"
        openMenuItem?.title = tr(.menuOpenWindow)
        settingsMenuItem?.title = tr(.menuSettings)
        quitMenuItem?.title = tr(.menuQuit)
        if let version = updateHintVersion {
            updateMenuItem?.title = String(format: tr(.menuUpdateAvailable), version)
        }
    }

    // ── Active update prompt (spec 2026-08-02) ──
    private let updatePrompt = UpdatePromptWindow()
    private var updateEvalTimer: Timer?
    /// Version whose download offer we already answered, so a repeated `.available`
    /// (e.g. after a manual check) does not answer it twice.
    private var prefetchedVersion: String?

    @MainActor private func handleUpdateState(_ state: UpdateState) {
        applyUpdateHint(UpdateHint.version(for: state))

        // Silent pre-download: answer the offer Sparkle is already holding open, so
        // the user's single click later is "restart", not "download, then wait".
        if case .available(let version, _) = state {
            guard prefetchedVersion != version else { return }
            prefetchedVersion = version
            updater.installNow()
            return
        }

        if case .readyToInstall = state { startUpdateEvaluation() } else { stopUpdateEvaluation() }
        evaluateUpdatePrompt()
    }

    /// Runs only while a downloaded update is pending. It is also what ends a
    /// snooze: the hourly update check stops once we are `readyToInstall`, so
    /// nothing else would ever look again.
    @MainActor private func startUpdateEvaluation() {
        guard updateEvalTimer == nil else { return }
        // Selector-based on purpose: the closure variant of scheduledTimer takes a
        // `@Sendable` block, and capturing the (non-Sendable) AppDelegate in it warns.
        updateEvalTimer = Timer.scheduledTimer(timeInterval: UpdatePrompt.evaluationInterval,
                                               target: self,
                                               selector: #selector(updateEvaluationTick),
                                               userInfo: nil,
                                               repeats: true)
    }

    @objc private func updateEvaluationTick() {
        Task { @MainActor in self.evaluateUpdatePrompt() }
    }

    @MainActor private func stopUpdateEvaluation() {
        updateEvalTimer?.invalidate()
        updateEvalTimer = nil
    }

    @MainActor private func evaluateUpdatePrompt() {
        guard !updatePrompt.isShowing else { return }
        let busy = recordingState != .idle || overlay.isActive || selfTimer.isRunning
            || PresentationCheck.isPresentingNow()
        guard case .show(let version) = UpdatePrompt.decide(state: updater.state, now: Date(),
                                                           snooze: appSettings.updateSnooze, busy: busy)
        else { return }

        updatePrompt.show(
            version: version,
            notes: Changelog.notes(Changelog.bundled(), for: version),
            design: appSettings.appDesign,
            onRestart: { [weak self] in self?.updater.relaunch() },
            onLater: { [weak self] in
                self?.appSettings.updateSnooze = UpdateSnooze(
                    version: version, until: Date().addingTimeInterval(UpdatePrompt.snoozeDuration))
            })
    }

    /// Show/hide the active update hint: a first "Update to X available…" menu
    /// item (opens Settings, where the themed update flow lives) plus a small
    /// accent dot on the status icon. `version == nil` removes both.
    private func applyUpdateHint(_ version: String?) {
        guard version != updateHintVersion else { return }
        updateHintVersion = version
        guard let menu = statusItem?.menu else { return }

        if let item = updateMenuItem { menu.removeItem(item); updateMenuItem = nil }
        if let sep = updateMenuSeparator { menu.removeItem(sep); updateMenuSeparator = nil }
        updateBadgeView?.removeFromSuperview()
        updateBadgeView = nil

        guard let version else { return }
        let item = NSMenuItem(title: String(format: tr(.menuUpdateAvailable), version),
                              action: #selector(openSettings), keyEquivalent: "")
        item.target = self
        let sep = NSMenuItem.separator()
        menu.insertItem(sep, at: 0)
        menu.insertItem(item, at: 0)
        updateMenuItem = item
        updateMenuSeparator = sep

        if let button = statusItem?.button {
            // Colored dot as a separate layer so the icon itself stays a
            // template image (auto-adapts to light/dark menu bars).
            let dot = NSView(frame: NSRect(x: button.bounds.maxX - 9, y: button.bounds.maxY - 9,
                                           width: 7, height: 7))
            dot.wantsLayer = true
            dot.layer?.backgroundColor = NSColor.dmAccent.cgColor
            dot.layer?.cornerRadius = 3.5
            dot.autoresizingMask = [.minXMargin, .minYMargin]
            button.addSubview(dot)
            updateBadgeView = dot
        }
    }

    private func setupPersistence() {
        _ = persistence
        appSettings.$historyLimit.combineLatest(appSettings.$historyUnlimited)
            .sink { [weak self] value, unlimited in
                self?.history.limit = HistoryLimit.effective(unlimited: unlimited, value: value)
            }.store(in: &cancellables)
        history.onError = { [weak self] error in
            self?.persistence.invalidate()
            OperationAlert.show(title: .historyFailedTitle, body: .historyFailedBody, error: error)
        }
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        preparingQuit = true
        imageImports.cancel()
        defer { preparingQuit = false }
        history.retryFailedWrites()
        persistence.saveCurrent()
        autoSaveQueue.sync {}  // let a running auto-save finish its file
        // The worker never waits for the UI thread; draining here cannot deadlock.
        // Refuse an unnoticed failed save on quit and keep the editable image open.
        guard history.flushIO() else {
            persistence.invalidate()
            return OperationAlert.confirmQuitWithoutSaving() ? .terminateNow : .terminateCancel
        }
        return .terminateNow
    }

    // MARK: - Capture

    /// Screenshot self-timer: waits `captureDelay` with the countdown HUD; false when
    /// the user cancelled with Esc. Runs inside the capture gate, so repeated hotkey
    /// presses during the countdown are ignored. Videos never wait.
    @MainActor private func waitForSelfTimer() async -> Bool {
        await selfTimer.run(seconds: appSettings.captureDelay.seconds)
    }

    @objc private func captureFull() {
        Task { @MainActor in
            await captureGate.perform({
                guard self.ensurePermission() else { return false }
                guard await self.waitForSelfTimer() else { return false }
                let cap = try await ScreenCapture.captureActive(showsCursor: self.appSettings.cursorInScreenshots)
                self.deliver(cap.image, at: ScreenCapture.nsScreen(for: cap.displayID)?.frame)
                return false
            }, report: { OperationAlert.show(title: .captureFailedTitle, body: .captureFailedBody, error: $0) })
        }
    }

    @objc private func captureArea() {
        Task { @MainActor in
            await captureGate.perform({
                guard self.ensurePermission() else { return false }
                // The delay runs BEFORE the screen is frozen, so menus / hover states
                // opened during the countdown end up in the selection overlay.
                guard await self.waitForSelfTimer() else { return false }
                self.beginAreaSelection(try await ScreenCapture.captureAll(showsCursor: self.appSettings.cursorInScreenshots))
                return true
            }, report: { OperationAlert.show(title: .captureFailedTitle, body: .captureFailedBody, error: $0) })
        }
    }

    @MainActor private func beginAreaSelection(_ caps: [DisplayCapture]) {
        overlay.begin(captures: caps, showLoupe: appSettings.showLoupe)
    }

    /// Captures the last area-selection rectangle again (same display, same
    /// coordinates) without the overlay, then continues like an area capture. Falls
    /// back to the normal selection when there is no area yet or its display is gone
    /// or changed resolution.
    @objc private func captureRepeatArea() {
        Task { @MainActor in
            await captureGate.perform({
                guard self.ensurePermission() else { return false }
                guard await self.waitForSelfTimer() else { return false }
                let cursor = self.appSettings.cursorInScreenshots
                if let area = self.lastArea,
                   let cap = try await ScreenCapture.capture(displayID: area.displayID, showsCursor: cursor),
                   let pixelRect = area.pixelRect(currentDisplaySize: cap.frameGlobal.size, scale: cap.scale),
                   let cropped = ImageUtils.crop(cap.image, to: pixelRect) {
                    self.deliver(cropped, at: CaptureGeometry.screenRect(selection: area.rect, in: cap.frameGlobal))
                    return false
                }
                self.lastArea = nil
                self.beginAreaSelection(try await ScreenCapture.captureAll(showsCursor: cursor))
                return true
            }, report: { OperationAlert.show(title: .captureFailedTitle, body: .captureFailedBody, error: $0) })
        }
    }

    /// Capture text (spec: OCR): area selection → on-device OCR → clipboard + toast.
    /// No editor, no history entry.
    @objc private func captureText() {
        Task { @MainActor in
            await captureGate.perform({
                guard self.ensurePermission() else { return false }
                let caps = try await ScreenCapture.captureAll()
                self.overlay.onCompleteRect = { [weak self] cap, pixelRect in
                    self?.captureGate.finish()
                    guard let region = ImageUtils.crop(cap.image, to: pixelRect) else { return }
                    self?.recognizeAndCopy(region)
                }
                self.overlay.beginRectSelection(captures: caps, showLoupe: self.appSettings.showLoupe)
                return true
            }, report: { OperationAlert.show(title: .captureFailedTitle, body: .captureFailedBody, error: $0) })
        }
    }

    /// "Copy text" in the editor / Quick-Edit: OCR on the open capture's ORIGINAL
    /// pixels (annotations are ignored), limited to the crop if one is set.
    @MainActor private func copyTextFromCurrent() {
        guard let image = model.image else { return }
        let source = model.crop.flatMap { ImageUtils.crop(image, to: $0) } ?? image
        recognizeAndCopy(source)
    }

    @MainActor private func recognizeAndCopy(_ image: CGImage) {
        Task { @MainActor in
            let design = self.appSettings.appDesign
            do {
                let text = try await TextRecognition.recognizeInBackground(image)
                if text.isEmpty {
                    ToastHUD.shared.show(tr(.noTextFound), success: false, design: design)
                } else if ImageUtils.copyText(text) {
                    ToastHUD.shared.show(tr(.textCopied), success: true, design: design)
                } else {
                    OperationAlert.show(title: .clipboardFailedTitle, body: .clipboardFailedBody)
                }
            } catch {
                NSLog("DMShot: text recognition failed: \(error)")
                ToastHUD.shared.show(tr(.textRecognitionFailed), success: false, design: design)
            }
        }
    }

    /// Recording lifecycle. start/stop are async, so hammering the hotkey used to
    /// interleave two lifecycles on the one shared recorder (a second start could
    /// run while stop was still finalizing, and stop's reset() then wiped the new
    /// recording's state). Toggles are ignored while transitioning.
    private enum RecordingState { case idle, starting, recording, stopping }
    private var recordingState: RecordingState = .idle

    /// Returns true when the hotkey press was consumed as a toggle (stop) or must
    /// be dropped because a transition is in flight; false = free to start.
    @MainActor private func handleRecordingToggle() -> Bool {
        switch recordingState {
        case .recording: finishRecording(); return true
        case .starting, .stopping: return true
        case .idle: return false
        }
    }

    @objc private func captureVideoFull() {
        Task { @MainActor in
            if self.handleRecordingToggle() { return }
            await captureGate.perform({
                guard self.ensurePermission() else { return false }
                let cap = try await ScreenCapture.captureActive()
                self.startRecording(source: VideoSource(displayID: cap.displayID, cropPoints: nil,
                                                        showsCursor: self.appSettings.cursorInRecordings),
                                    on: ScreenCapture.nsScreen(for: cap.displayID))
                return false
            }, report: { OperationAlert.show(title: .captureFailedTitle, body: .captureFailedBody, error: $0) })
        }
    }

    @objc private func captureVideoArea() {
        Task { @MainActor in
            if self.handleRecordingToggle() { return }
            await captureGate.perform({
                guard self.ensurePermission() else { return false }
                let caps = try await ScreenCapture.captureAll()
                self.overlay.onCompleteRect = { [weak self] cap, pixelRect in
                    self?.captureGate.finish()
                    let pts = CGRect(x: pixelRect.minX / cap.scale, y: pixelRect.minY / cap.scale,
                                     width: pixelRect.width / cap.scale, height: pixelRect.height / cap.scale)
                    guard let self else { return }
                    self.startRecording(source: VideoSource(displayID: cap.displayID, cropPoints: pts,
                                                            showsCursor: self.appSettings.cursorInRecordings),
                                         on: ScreenCapture.nsScreen(for: cap.displayID))
                }
                self.overlay.beginRectSelection(captures: caps, showLoupe: self.appSettings.showLoupe)
                return true
            }, report: { OperationAlert.show(title: .captureFailedTitle, body: .captureFailedBody, error: $0) })
        }
    }

    @MainActor private func startRecording(source: VideoSource, on screen: NSScreen?) {
        guard recordingState == .idle else { return }
        recordingState = .starting
        let control = RecordingControlWindow(
            onStop: { [weak self] in self?.finishRecording() },
            onCancel: { [weak self] in self?.cancelRecording() })
        recordingControl = control
        recorder.onElapsed = { [weak self] t in self?.recordingControl?.update(elapsed: t) }
        recorder.onAutoStop = { [weak self] in self?.finishRecording() }
        recorder.onStreamError = { [weak self] error in self?.handleStreamError(error) }
        Task {
            do {
                try await recorder.start(source: source)
                // The recording may already have failed again (handleStreamError
                // owns the teardown then) — don't revive it.
                guard self.recordingState == .starting else { return }
                control.show(on: screen)
                // Section recording: keep an accent frame around the captured region
                // (drawn just outside the SCStream sourceRect, so it isn't recorded).
                if let crop = source.cropPoints, let screenFrame = screen?.frame {
                    let region = CaptureGeometry.screenRect(selection: crop, in: screenFrame)
                    let frame = RecordingRegionFrame()
                    frame.show(regionGlobal: region)
                    self.recordingFrame = frame
                }
                // Get DM Screenshot out of the way (and out of the recording): hide
                // the app so the user's app returns to front. The Stop control and
                // the region frame stay visible (canHide = false).
                NSApp.hide(nil)
                self.recordingState = .recording
            }
            catch {
                NSLog("recorder start failed: \(error)")
                self.recordingControl = nil
                self.recordingState = .idle
                self.showRecordingError(error)
            }
        }
    }

    @MainActor private func cancelRecording() {
        guard recordingState == .recording else { return }
        recordingState = .stopping
        recordingControl?.close(); recordingControl = nil
        recordingFrame?.close(); recordingFrame = nil
        Task {
            await recorder.cancel()
            await MainActor.run { self.recordingState = .idle }
        }
    }

    @MainActor private func finishRecording() {
        guard recordingState == .recording else { return }
        recordingState = .stopping
        recordingControl?.close(); recordingControl = nil
        recordingFrame?.close(); recordingFrame = nil
        Task {
            let url = await recorder.stop()
            await MainActor.run {
                self.recordingState = .idle
                if let url { self.showPreview(movURL: url) }
                else { self.showRecordingError(nil) }  // was silently nothing
            }
        }
    }

    /// The stream died under a live recording (display unplugged, permission
    /// revoked). Tear down the HUD and salvage what was written so far.
    @MainActor private func handleStreamError(_ error: Error) {
        guard recordingState == .recording || recordingState == .starting else { return }
        recordingState = .stopping
        recordingControl?.close(); recordingControl = nil
        recordingFrame?.close(); recordingFrame = nil
        Task {
            let url = await recorder.stop()
            await MainActor.run {
                self.recordingState = .idle
                if let url { self.showPreview(movURL: url) }
                else { self.showRecordingError(error) }
            }
        }
    }

    @MainActor private func showRecordingError(_ error: Error?) {
        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = tr(.recordingFailedTitle)
        alert.informativeText = error.map { String(format: tr(.recordingFailedBody), $0.localizedDescription) }
            ?? tr(.recordingFailedBodyGeneric)
        alert.addButton(withTitle: tr(.ok))
        alert.runModal()
    }

    @MainActor private func showPreview(movURL: URL) {
        previewWindow?.close()  // tear down any prior preview before replacing (avoids live-dealloc crash)
        previewWindow = nil
        let preview = VideoPreviewWindow(
            movURL: movURL,
            onCreateGIF: { [weak self] data, thumb in self?.deliverGIF(data: data, thumbnail: thumb) },
            onDiscard: { NSApp.hide(nil) })  // nothing to show — step back to the user's app
        preview.show()
        self.previewWindow = preview
    }

    @MainActor private func deliverGIF(data: Data, thumbnail: CGImage) {
        let id = UUID().uuidString
        let fileURL = FileManager.default.temporaryDirectory.appendingPathComponent("\(id).gif")
        // The clipboard entry references this file; if it never lands, pasting
        // gives the user an empty result with no hint why.
        guard SaveGuard.performOrAlert({ try data.write(to: fileURL) }) else { return }
        let copied = ImageUtils.copyGIF(data: data, fileURL: fileURL)
        history.addVideo(id: id, gifData: data, thumbnail: thumbnail)
        if appSettings.autoSaveCaptures {
            autoSave(ext: "gif") { data }
        }
        NSLog("DMShot: created GIF %.1f MB (%d bytes)", Double(data.count) / 1_048_576, data.count)
        // Play the freshly created GIF right away (Copy / Save in one window),
        // brought to the front. It's also saved to history.
        gifViewer?.close()
        let viewer = GIFViewerWindow(defaultSaveFolder: { [appSettings] in appSettings.defaultSaveFolder })
        viewer.show(gifData: data, title: tr(.gifViewerTitle),
                    onConvert: gifConvertHandler(id: id))
        gifViewer = viewer
        if !copied { OperationAlert.show(title: .clipboardFailedTitle, body: .clipboardFailedBody) }
    }

    /// Post-hoc Standard→Small for the GIF viewer: re-encode off-main, replace
    /// the history entry in place, refresh the clipboard, hand the small GIF
    /// back to the viewer. Nil = conversion failed, original stays.
    private func gifConvertHandler(id: String) -> (Data) async -> Data? {
        { [weak self] data in
            let result = await Task.detached(priority: .userInitiated) {
                GIFResample.makeSmall(gifData: data)
            }.value
            guard let result, let self else { return nil }
            await MainActor.run {
                self.history.updateVideo(id: id, gifData: result.data, thumbnail: result.thumbnail)
                let fileURL = FileManager.default.temporaryDirectory.appendingPathComponent("\(id).gif")
                if SaveGuard.performOrAlert({ try result.data.write(to: fileURL) }) {
                    if !ImageUtils.copyGIF(data: result.data, fileURL: fileURL) {
                        OperationAlert.show(title: .clipboardFailedTitle, body: .clipboardFailedBody)
                    }
                }
                NSLog("DMShot: converted GIF %@ to Small (%.1f MB)", id,
                      Double(result.data.count) / 1_048_576)
            }
            return result.data
        }
    }

    /// Returns true if Screen Recording is granted. If not, shows exactly ONE
    /// prompt and aborts the capture: the native system prompt the first time
    /// (which also registers the app in the Screen Recording list), or — once the
    /// user has already responded and it's still missing — our alert that opens
    /// System Settings (the native prompt won't reappear after that).
    private func ensurePermission() -> Bool {
        if ScreenPermission.hasAccess { return true }
        let key = "didRequestScreenAccess"
        if UserDefaults.standard.bool(forKey: key) {
            showPermissionOnboarding()
        } else {
            UserDefaults.standard.set(true, forKey: key)
            ScreenPermission.request()
        }
        return false
    }

    // @MainActor: deliver() does UI work and calls main-actor-isolated showQuickEdit(); all callers already run on the main thread.
    @MainActor private func deliver(_ image: CGImage, at screenFrame: CGRect?) {
        persistence.saveCurrent()
        let id = UUID().uuidString
        model.useFrameDefaults()
        history.addCapture(id: id, original: image, annotations: [], background: model.backgroundStyle)
        model.load(image: image, entryID: id)
        if model.backgroundEnabled { persistence.saveCurrent() }
        else { persistence.markCurrentSaved() }
        let copied = ImageUtils.copyToClipboard(image)
        autoSaveCapture(image)
        lastCaptureScreenFrame = screenFrame
        lastCaptureEntryID = id
        switch appSettings.afterCapture {
        case .mainWindow: showEditor()
        case .quickEdit: showQuickEdit()
        }
        if !copied { OperationAlert.show(title: .clipboardFailedTitle, body: .clipboardFailedBody) }
    }

    // MARK: - Auto-save (Settings → Saving)

    /// Writes the raw capture — the same pixels the clipboard just got — once, in the
    /// chosen format. Imports are not captures and are never auto-saved.
    @MainActor private func autoSaveCapture(_ image: CGImage) {
        guard appSettings.autoSaveCaptures else { return }
        let format = appSettings.imageFormat
        autoSave(ext: format.fileExtension) { ImageUtils.encoded(image, as: format) }
    }

    /// Never shows a dialog up front; a failure is reported once, after the capture
    /// has already been delivered (editor / Quick Edit / clipboard are unaffected).
    @MainActor private func autoSave(ext: String, data: @escaping () -> Data?) {
        let folder = AutoSave.folder(defaultPath: appSettings.defaultSaveFolder)
        let date = Date()
        autoSaveQueue.async { [weak self] in
            let result = Result<URL, Error> {
                guard let encoded = data() else { throw CocoaError(.fileWriteUnknown) }
                return try AutoSave.write(encoded, ext: ext, to: folder, date: date)
            }
            Task { @MainActor in self?.autoSaveFinished(result) }
        }
    }

    @MainActor private func autoSaveFinished(_ result: Result<URL, Error>) {
        switch result {
        case .success:
            autoSaveFailureShown = false
        case .failure(let error):
            NSLog("DMShot: auto-save failed: \(error)")
            guard !autoSaveFailureShown, !preparingQuit else { return }
            autoSaveFailureShown = true
            // Non-blocking (the capture itself was already delivered): a modal alert would
            // interrupt whatever the user captured for. Windows shows a tray balloon.
            ToastHUD.shared.show(tr(.autoSaveFailedTitle), success: false, design: appSettings.appDesign)
        }
    }

    /// "Reset all settings" (confirmed in Settings → General). Everything applies live:
    /// the design and language publishers restyle windows and rebuild menus, the
    /// shortcut store's onChange re-registers the hotkeys. History is left alone.
    private func resetAllSettings() {
        appSettings.resetToDefaults()
        Localizer.shared.language = appSettings.language
        shortcutStore.reset()
        model.resetRememberedDefaults()
        SaveLocation.sessionFolder = nil
        autoSaveFailureShown = false
    }

    @MainActor private func showQuickEdit() {
        editorWindow?.orderOut(nil)  // bar XOR main window: hide editor to prevent split focus
        quickEditOverlay?.close()
        guard let image = model.image else { return }
        // Where to show the framed capture: its real on-screen rect if known,
        // else a centred fallback sized to the image points on the active screen.
        let mouseScreen = NSScreen.screens.first { $0.frame.contains(NSEvent.mouseLocation) }
        let screen = lastCaptureScreenFrame
            .flatMap { f in NSScreen.screens.first { $0.frame.intersects(f) } }
            ?? mouseScreen ?? NSScreen.main ?? NSScreen.screens[0]
        let captureFrame = lastCaptureScreenFrame ?? centeredFrame(for: image, on: screen)
        let overlay = QuickEditOverlay(
            model: model,
            captureFrameGlobal: captureFrame,
            screen: screen,
            appDesign: appSettings.appDesign,
            onCopy: { [weak self] in self?.copyCurrent() },
            onSave: { [weak self] in self?.saveCurrent() },
            onCopyText: { [weak self] in self?.copyTextFromCurrent() },
            onPin: { [weak self] in self?.pinCurrent() },
            onEditInMain: { [weak self] in self?.dismissQuickEdit(); self?.showEditor() },
            onClose: { [weak self] in self?.persistence.saveCurrent(); self?.quickEditOverlay = nil })
        quickEditOverlay = overlay
        overlay.show()
    }

    @MainActor private func dismissQuickEdit() {
        persistence.saveCurrent()
        quickEditOverlay?.close()
        quickEditOverlay = nil
    }

    /// Fallback frame (global, bottom-left) centring the capture on `screen`,
    /// at its point size (image pixels ÷ screen backing scale), clamped to fit.
    private func centeredFrame(for image: CGImage, on screen: NSScreen) -> CGRect {
        let pts = CGFloat(screen.backingScaleFactor == 0 ? 2 : screen.backingScaleFactor)
        var w = CGFloat(image.width) / pts
        var h = CGFloat(image.height) / pts
        let maxW = screen.frame.width * 0.8, maxH = screen.frame.height * 0.8
        let k = min(1, maxW / w, maxH / h)
        w *= k; h *= k
        return CGRect(
            x: screen.frame.midX - w / 2,
            y: screen.frame.midY - h / 2,
            width: w, height: h)
    }

    // MARK: - Editor window

    // @MainActor (like showQuickEdit): all call sites already run on the main
    // actor (applicationDidFinishLaunching, deliver(), the menu selector, the
    // onEditInMain closure), and the body calls the main-actor-isolated
    // dismissQuickEdit().
    @MainActor @objc private func showEditor() {
        // bar XOR main window: never leave the quick-edit overlay canvas live
        // beside the editor canvas — two canvases sharing the model would drive a
        // zoom-% redraw loop (see CanvasView.updateZoomIndicator). showQuickEdit()
        // already hides the editor for the reverse transition.
        dismissQuickEdit()
        if editorWindow == nil {
            let view = EditorView(
                model: model, history: history, settings: appSettings, shortcuts: shortcutStore,
                onCopy: { [weak self] in self?.copyCurrent() },
                onSave: { [weak self] in self?.saveCurrent() },
                onPin: { [weak self] in self?.pinCurrent() },
                onCaptureFull: { [weak self] in self?.captureFull() },
                onCaptureArea: { [weak self] in self?.captureArea() },
                onVideoFull: { [weak self] in self?.captureVideoFull() },
                onVideoArea: { [weak self] in self?.captureVideoArea() },
                onSelectHistory: { [weak self] id in self?.loadHistory(id) },
                onDeleteHistory: { [weak self] id in self?.deleteHistory(id) },
                onOpenSettings: { [weak self] in self?.openSettings() },
                onOpenImage: { [weak self] in self?.openImage() },
                onDropImages: { [weak self] urls in self?.importFiles(urls) },
                onSaveSelected: { [weak self] ids, completion in self?.saveSelected(ids, completion: completion) },
                onCopyText: { [weak self] in self?.copyTextFromCurrent() })
            let win = NSWindow(
                contentRect: NSRect(x: 0, y: 0, width: 1100, height: 720),
                styleMask: [.titled, .closable, .miniaturizable, .resizable],
                backing: .buffered, defer: false)
            win.title = "DM Screenshot"
            configureWindow(win, design: appSettings.appDesign, backdrop: .chrome)
            win.contentView = NSHostingView(rootView: view)
            win.delegate = self
            win.isReleasedWhenClosed = false
            win.center()
            editorWindow = win
        }
        editorWindow?.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    @objc private func openSettings() {
        if settingsWindow == nil {
            let version = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "0.13.0"
            let win = NSWindow(
                contentRect: NSRect(x: 0, y: 0, width: 640, height: 420),
                styleMask: [.titled, .closable], backing: .buffered, defer: false)
            win.title = tr(.settingsTitle)
            configureWindow(win, design: appSettings.appDesign, backdrop: .brandGradient)
            win.contentView = NSHostingView(rootView: SettingsView(
                store: shortcutStore, settings: appSettings, appVersion: version, updater: updater,
                onResetAll: { [weak self] in self?.resetAllSettings() }))
            win.delegate = self
            win.isReleasedWhenClosed = false
            win.center()
            settingsWindow = win
        }
        settingsWindow?.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    /// What a window's titlebar has to blend into. `titlebarAppearsTransparent`
    /// makes the strip show the window background, so picking the wrong one draws
    /// a visible band: the editor's chrome runs up to the top edge, while the
    /// settings window carries the brand gradient whose top stop is --dm-bg.
    private enum WindowBackdrop {
        case chrome
        case brandGradient
    }

    private func configureWindow(_ win: NSWindow, design: AppDesign, backdrop: WindowBackdrop) {
        switch backdrop {
        case .chrome: win.backgroundColor = design.panelNSColor
        case .brandGradient: win.backgroundColor = design.appNSColor
        }
        win.titlebarAppearsTransparent = true
        win.titleVisibility = .visible
        win.appearance = NSAppearance(named: .darkAqua)
    }

    private func applyDesignToWindows(_ design: AppDesign) {
        if let editorWindow { configureWindow(editorWindow, design: design, backdrop: .chrome) }
        if let settingsWindow { configureWindow(settingsWindow, design: design, backdrop: .brandGradient) }
    }

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        persistence.saveCurrent()
        sender.orderOut(nil)  // hide; keep the tray app alive
        return false
    }

    /// Closing only hides (above), so without this a click on the dock icon of
    /// the running app did nothing at all — it looked like a dead app. Windows
    /// handles the same case on relaunch (`App.ShowMainWindowFromRelaunch`).
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if ReopenPolicy.shouldShowEditor(hasVisibleWindows: flag) { showEditor() }
        return true
    }

    // MARK: - Image import

    @MainActor @objc private func openImage() {
        guard !imageImports.isBusy && !preparingQuit else { return }
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.png, .jpeg]
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false
        if panel.runModal() == .OK { importFiles(panel.urls) }
    }

    @MainActor private func importFiles(_ urls: [URL]) {
        guard !imageImports.isBusy && !preparingQuit else { return }
        guard urls.count == 1 else { showImportError(ImageImport.Failure.oneImage); return }
        startImport(.file(urls[0]))
    }

    /// Standard selector lets NSTextView consume text paste first. The fallback
    /// only imports while the main editor is key, never from Settings or Quick Edit.
    @MainActor @objc func paste(_ sender: Any?) {
        guard NSApp.keyWindow === editorWindow, focusedTextEditor() == nil, !imageImports.isBusy && !preparingQuit else { return }
        do { startImport(try ImageImport.clipboardInput(.general)) }
        catch { showImportError(error) }
    }

    @MainActor private func startImport(_ input: ImageImport.Input) {
        guard !preparingQuit else { return }
        imageImports.start(decode: {
            try await Task.detached(priority: .userInitiated) { try input.decode() }.value
        }, accept: { [weak self] image in
            guard let self else { return }
            self.persistence.importImage(image)
            self.lastCaptureScreenFrame = nil
            self.showEditor()
        }, report: { [weak self] error in self?.showImportError(error) })
    }

    private func showImportError(_ error: Error) {
        let body: L
        switch error as? ImageImport.Failure {
        case .tooLarge: body = .importTooLarge
        case .oneImage: body = .importOneImage
        case .invalid: body = .importInvalid
        case nil: body = .importFailedBody
        }
        OperationAlert.show(title: .importFailedTitle, body: body, error: error)
    }

    // MARK: - Main-menu actions
    //
    // Menu items are nil-targeted, so these are reached through the responder
    // chain. They must stay `@objc` or the item greys out and does nothing.

    @objc private func menuSave() { saveCurrent() }

    /// Reached only when no nearer responder handled it — i.e. not while the
    /// inline text editor is focused, where NSTextView copies the selected text.
    @objc func copy(_ sender: Any?) { copyCurrent() }

    @objc func delete(_ sender: Any?) { model.removeSelected() }

    // Undo/redo bypass the responder chain, so they check for the text editor
    // themselves — otherwise ⌘Z while typing would undo the drawing.
    @objc private func menuUndo() {
        if let text = focusedTextEditor() { text.undoManager?.undo() } else { model.undo() }
    }

    @objc private func menuRedo() {
        if let text = focusedTextEditor() { text.undoManager?.redo() } else { model.redo() }
    }

    private func focusedTextEditor() -> NSResponder? {
        let responder = NSApp.keyWindow?.firstResponder
        return MenuRouting.routesToTextEditor(firstResponder: responder) ? responder : nil
    }

    // MARK: - Actions

    private func copyCurrent() {
        persistence.saveCurrent()
        guard let img = model.flatten() else { return }
        guard ImageUtils.copyToClipboard(img) else {
            OperationAlert.show(title: .clipboardFailedTitle, body: .clipboardFailedBody)
            return
        }
        quickEditOverlay?.close()
        quickEditOverlay = nil
        NSApp.hide(nil)  // return focus to the previous app so ⌘V pastes immediately
    }

    private func saveCurrent() {
        persistence.saveCurrent()
        guard let img = model.flatten() else { return }
        saveImage(img)
    }

    /// Save panel for an already flattened image (editor, Quick Edit, pins).
    private func saveImage(_ img: CGImage) {
        let format = appSettings.imageFormat
        let panel = NSSavePanel()
        panel.allowedContentTypes = [format.contentType]
        let dir = SaveLocation.effective(appSettings.defaultSaveFolder)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        panel.directoryURL = dir
        let base = ScreenshotFilename.base(for: Date())
        panel.nameFieldStringValue = ScreenshotFilename.unique(base: base, ext: format.fileExtension) { name in
            return FileManager.default.fileExists(atPath: dir.appendingPathComponent(name).path)
        }
        if panel.runModal() == .OK, let url = panel.url {
            // The user picked a location and pressed Save; silence here means
            // they walk away believing the file exists.
            // A typed .png/.jpg wins over the setting, so content always matches the name.
            let chosen = SaveImageFormat.forFileExtension(url.pathExtension) ?? format
            if SaveGuard.performOrAlert({
                guard let data = ImageUtils.encoded(img, as: chosen) else { throw CocoaError(.fileWriteUnknown) }
                try data.write(to: url)
            }) {
                SaveLocation.remember(savedFile: url, defaultPath: appSettings.defaultSaveFolder)
            }
        }
    }

    /// Pins the current image — rendered exactly like Copy (annotations + frame) —
    /// in a floating always-on-top window: 1:1 in points, clamped to 80 % of the
    /// screen, centred where the capture came from when known. Quick Edit is a
    /// finishing step like Copy, so it is dismissed; the editor stays as it is.
    @MainActor private func pinCurrent() {
        persistence.saveCurrent()
        guard let img = model.flatten() else { return }
        let origin = (lastCaptureEntryID != nil && lastCaptureEntryID == model.entryID) ? lastCaptureScreenFrame : nil
        if quickEditOverlay != nil { dismissQuickEdit() }
        let mouseScreen = NSScreen.screens.first { $0.frame.contains(NSEvent.mouseLocation) }
        let screen = origin.flatMap { f in NSScreen.screens.first { $0.frame.intersects(f) } }
            ?? mouseScreen ?? NSScreen.main ?? NSScreen.screens[0]
        let natural = PinGeometry.naturalSize(pixelWidth: img.width, pixelHeight: img.height,
                                              scale: screen.backingScaleFactor)
        let frame = PinGeometry.initialFrame(natural: natural, visible: screen.visibleFrame,
                                             preferredCenter: origin.map { CGPoint(x: $0.midX, y: $0.midY) })
        let pin = PinWindow(image: img, natural: natural, frame: frame, design: appSettings.appDesign,
                            onSave: { [weak self] image in self?.saveImage(image) })
        pin.onClosed = { [weak self] closed in self?.pins.removeAll { $0 === closed } }
        pin.otherDockedFrames = { [weak self] me in
            self?.pins.filter { $0 !== me && $0.isDocked }.map(\.frame) ?? []
        }
        pins.append(pin)
        pin.show()
        showPinHintIfNeeded()
    }

    /// The first few pins explain themselves — a pin opens exactly over the captured
    /// spot, so without a hint it can look as if nothing happened.
    @MainActor private func showPinHintIfNeeded() {
        let key = "pinHintsShown", limit = 3
        let shown = UserDefaults.standard.integer(forKey: key)
        guard shown < limit else { return }
        UserDefaults.standard.set(shown + 1, forKey: key)
        ToastHUD.shared.show(tr(.pinHint), success: true, design: appSettings.appDesign, duration: 4)
    }

    private func saveSelected(_ ids: Set<String>, completion: @escaping (Set<String>) -> Void) {
        let folder: URL
        if let session = SaveLocation.sessionFolder { folder = session }
        else if let configured = SaveLocation.configured(appSettings.defaultSaveFolder) { folder = configured }
        else {
            guard let chosen = SaveLocation.choose(current: "") else { completion([]); return }
            folder = chosen
            appSettings.defaultSaveFolder = chosen.path
        }
        persistence.saveCurrent()
        history.export(ids: ids, to: folder, format: appSettings.imageFormat) { result in
            completion(Set(result.saved))
            let alert = NSAlert()
            alert.messageText = tr(result.failed.isEmpty ? .batchSaveDoneTitle : .saveFailedTitle)
            var message = String(format: tr(.batchSaveDone), result.saved.count, folder.path)
            if let first = result.failed.first {
                message += "\n\n" + String(format: tr(.batchSavePartial), result.failed.count, ids.count)
                message += "\n" + first.error.localizedDescription
            }
            alert.informativeText = message
            alert.addButton(withTitle: tr(.ok))
            alert.runModal()
        }
    }

    private func loadHistory(_ id: String) {
        persistence.saveCurrent()
        if history.items.first(where: { $0.id == id })?.kind == .video {
            if let data = history.loadGIF(id) {
                let fileURL = FileManager.default.temporaryDirectory.appendingPathComponent("\(id).gif")
                guard SaveGuard.performOrAlert({ try data.write(to: fileURL) }) else { return }
                let copied = ImageUtils.copyGIF(data: data, fileURL: fileURL)
                gifViewer?.close()  // as in deliverGIF: don't orphan a live viewer window
                let viewer = GIFViewerWindow(defaultSaveFolder: { [appSettings] in appSettings.defaultSaveFolder })
                viewer.show(gifData: data, title: tr(.gifViewerTitle),
                            onConvert: gifConvertHandler(id: id))
                gifViewer = viewer
                if !copied { OperationAlert.show(title: .clipboardFailedTitle, body: .clipboardFailedBody) }
            }
            return
        }
        persistence.load(id)
    }

    private func deleteHistory(_ id: String) {
        let wasCurrent = (model.entryID == id)
        history.delete(id)
        guard wasCurrent else { return }
        // The open capture was just deleted: fall back to the newest remaining
        // entry, or detach so debounced persistence won't recreate the files.
        if let next = history.items.first(where: { $0.kind == .image }) {
            persistence.load(next.id)
        } else {
            model.entryID = nil
            persistence.invalidate()
        }
    }

    // MARK: - Permission

    private func showPermissionOnboarding() {
        let alert = NSAlert()
        alert.messageText = tr(.permTitle)
        alert.informativeText = tr(.permBody)
        alert.addButton(withTitle: tr(.relaunchNow))
        alert.addButton(withTitle: tr(.openSystemSettings))
        alert.addButton(withTitle: tr(.cancel))
        switch alert.runModal() {
        case .alertFirstButtonReturn:
            relaunchApp()
        case .alertSecondButtonReturn:
            if let url = URL(string:
                "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture") {
                NSWorkspace.shared.open(url)
            }
        default:
            break
        }
    }

    /// Relaunch the app so a freshly granted Screen Recording permission takes
    /// effect (CGPreflightScreenCaptureAccess only refreshes on a new launch).
    private func relaunchApp() {
        let path = Bundle.main.bundlePath
        let task = Process()
        task.launchPath = "/usr/bin/open"
        task.arguments = ["-n", path]
        try? task.run()
        NSApp.terminate(nil)
    }
}
