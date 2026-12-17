#if os(macOS)
import AppKit
import ApplicationServices
import Carbon.HIToolbox
import Combine
import Foundation
import SwiftUI
import UniformTypeIdentifiers

public enum NativeUntypeUILauncher {
    public static func launchBlockingOnCurrentThread() throws -> Int32 {
        guard Thread.isMainThread else {
            throw UntypeError.invalidConfiguration("Native UI must be launched from the main thread.")
        }
        return MainActor.assumeIsolated {
            NativeUntypeUIApplication.run()
        }
    }

    public static func launch() async throws -> Int32 {
        return await withCheckedContinuation { continuation in
            DispatchQueue.main.async {
                let code = MainActor.assumeIsolated {
                    NativeUntypeUIApplication.run()
                }
                continuation.resume(returning: code)
            }
        }
    }
}

@MainActor
private enum NativeUntypeUIApplication {
    static func run() -> Int32 {
        let app = NSApplication.shared
        let delegate = UntypeAppDelegate()
        app.delegate = delegate
        // Menu-bar app: no Dock icon; the window is opened from the menu-bar icon.
        app.setActivationPolicy(.accessory)
        app.run()
        return delegate.exitCode
    }
}

private func dispatchToUI(_ work: @escaping @MainActor @Sendable () -> Void) {
    DispatchQueue.main.async {
        MainActor.assumeIsolated {
            work()
        }
    }
}

@MainActor
private final class UntypeAppDelegate: NSObject, NSApplicationDelegate, NSWindowDelegate {
    var exitCode: Int32 = ExitCode.success.rawValue
    private var model: UntypeUIModel?
    private var window: NSWindow?
    private var overlay: UntypeOverlayController?
    private var hotkeyMonitor: UntypeHotkeyMonitor?
    private var compactCancellable: AnyCancellable?
    private var recordingCancellable: AnyCancellable?
    private var menuBar: UntypeMenuBarController?
    private var settingsWindow: UntypeSettingsWindowController?
    private var transcriptionWindow: UntypeTranscriptionWindowController?
    private var assistantWindow: UntypeAssistantWindowController?
    private var updateWindow: UntypeUpdateWindowController?
    private var wasCompactWindow: Bool = false

    private static let miniSize = NSSize(width: 440, height: 260)
    private static let mainMinSize = NSSize(width: 860, height: 620)

    func applicationDidFinishLaunching(_ notification: Notification) {
        configureApplicationMenu()
        let model = UntypeUIModel()
        let overlay = UntypeOverlayController(model: model)
        let hotkeyMonitor = UntypeHotkeyMonitor(model: model)
        model.overlay = overlay
        model.hotkeyMonitor = hotkeyMonitor
        self.model = model
        self.overlay = overlay
        self.hotkeyMonitor = hotkeyMonitor
        model.appendEvent("diagnostic.info: [untype] running untype \(UntypeAppVersion.current.label)")
        model.configureHotkeyServices()
        overlay.applyAlwaysVisible()
        model.startCalendarWatch()

        let content = UntypeRootView(model: model)
        let initialCompact = model.settings.compactWindow
        wasCompactWindow = initialCompact
        let contentRect = NSRect(
            x: 0,
            y: 0,
            width: initialCompact ? Self.miniSize.width : model.settings.windowWidth,
            height: initialCompact ? Self.miniSize.height : model.settings.windowHeight
        )
        let window = NSWindow(
            contentRect: contentRect,
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered,
            defer: false
        )
        window.title = "untype"
        window.contentMinSize = initialCompact ? Self.miniSize : Self.mainMinSize
        window.titleVisibility = .hidden
        window.titlebarAppearsTransparent = true
        window.styleMask.insert(.fullSizeContentView)
        window.contentView = NSHostingView(rootView: content)
        window.delegate = self
        window.isReleasedWhenClosed = false
        window.center()
        self.window = window

        let settingsWindow = UntypeSettingsWindowController(model: model)
        self.settingsWindow = settingsWindow
        let menuBar = UntypeMenuBarController(
            window: window,
            model: model,
            openTab: { [weak self] tab in self?.showMainWindow(tab: tab) },
            openSettings: { [weak settingsWindow] in settingsWindow?.show(tab: nil) }
        )
        self.menuBar = menuBar
        model.showMainWindow = { [weak self] tab in
            self?.showMainWindow(tab: tab)
        }
        model.showSettingsWindow = { [weak settingsWindow] tab in
            settingsWindow?.show(tab: tab)
        }
        // Updates (plan-079): look for a newer release from time to time
        // and offer it.
        let updateWindow = UntypeUpdateWindowController(model: model.updater)
        self.updateWindow = updateWindow
        model.updater.onEvent = { [weak model] line in
            model?.appendEvent(line)
        }
        model.updater.busyReason = { [weak model] in
            model?.updateBusyReason
        }
        model.updater.showOffer = { [weak updateWindow] in
            updateWindow?.show()
        }
        model.updater.start()
        // The meeting assistant (plan-078).
        let assistantWindow = UntypeAssistantWindowController(model: model.assistant)
        self.assistantWindow = assistantWindow
        model.assistant.onEvent = { [weak model] line in
            model?.appendEvent(line)
        }
        model.assistantWindowIsKey = { [weak assistantWindow] in
            assistantWindow?.isKey ?? false
        }
        model.showAssistantWindow = { [weak assistantWindow, weak model] in
            model?.prepareAssistantMeeting()
            assistantWindow?.show()
        }
        // The meeting's action items, each one handed to Claude Code (plan-080).
        model.actionItems.onFind = { [weak model] in
            model?.findActionItems()
        }
        model.actionItems.onLaunch = { [weak model] item in
            model?.launchClaude(on: item)
        }
        let transcriptionWindow = UntypeTranscriptionWindowController(feed: model.transcriptFeed, actionItems: model.actionItems, openAssistant: { [weak model] in
            model?.showAssistantWindow?()
        })
        self.transcriptionWindow = transcriptionWindow
        model.showTranscriptionWindow = { [weak transcriptionWindow] in
            transcriptionWindow?.show()
        }
        recordingCancellable = model.$captureState
            .map { $0 == "recording" }
            .removeDuplicates()
            .receive(on: RunLoop.main)
            .sink { [weak menuBar] recording in
                menuBar?.setRecording(recording)
            }
        menuBar.presentAtLaunch(needsSetup: Self.needsSetup(model.settings))

        // React to compact-window toggles from the toolbar.
        compactCancellable = model.$settings
            .map(\.compactWindow)
            .removeDuplicates()
            .receive(on: RunLoop.main)
            .sink { [weak self] compact in
                self?.applyCompactWindow(compact)
            }
    }

    /// Main window at a monitor tab; leaves compact mode, which has no tabs.
    private func showMainWindow(tab: String) {
        guard let model else { return }
        if model.settings.compactWindow {
            model.updateLayout(compactWindow: false)
        }
        model.updateLayout(selectedMonitorTab: tab)
        menuBar?.showWindow()
    }

    @objc private func showTranscriptFromMenu() {
        showMainWindow(tab: "transcript")
    }

    @objc private func showHistoryFromMenu() {
        showMainWindow(tab: "history")
    }

    @objc private func showSettingsFromMenu() {
        settingsWindow?.show(tab: nil)
    }

    /// Same rule as the welcome sheet: show the window at launch while
    /// microphone, Accessibility or credentials still need attention.
    private static func needsSetup(_ settings: UntypeUISettings) -> Bool {
        if settings.compactWindow || UntypeOnboardingView.recentlySkipped() {
            return false
        }
        let micOK = UntypeStatusToneMap.microphone(settings.microphoneStatus) == .ok
        let axOK = UntypeStatusToneMap.accessibility(settings.accessibilityStatus) == .ok
        let credOK = UntypeStatusToneMap.credential(settings.apiKeyStatus) == .ok
        return !(micOK && axOK && credOK)
    }

    private func applyCompactWindow(_ compact: Bool) {
        guard let window, let model else { return }
        if compact == wasCompactWindow { return }
        wasCompactWindow = compact
        if compact {
            window.contentMinSize = Self.miniSize
            var frame = window.frame
            frame.origin.y += frame.size.height - Self.miniSize.height
            frame.size = window.frameRect(forContentRect: NSRect(origin: .zero, size: Self.miniSize)).size
            window.setFrame(frame, display: true, animate: true)
        } else {
            window.contentMinSize = Self.mainMinSize
            let target = NSSize(width: model.settings.windowWidth, height: model.settings.windowHeight)
            var frame = window.frame
            frame.origin.y -= target.height - frame.size.height
            frame.size = window.frameRect(forContentRect: NSRect(origin: .zero, size: target)).size
            window.setFrame(frame, display: true, animate: true)
        }
    }

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        guard sender === window else {
            return true
        }
        menuBar?.handleCloseRequest()
        return false
    }

    func windowDidResize(_ notification: Notification) {
        guard let window = notification.object as? NSWindow else {
            return
        }
        // Only persist resize while not in compact mode — compact-window size is fixed.
        guard let model, !model.settings.compactWindow else { return }
        // A restored autosaved frame can be smaller than the persisted minimum
        // (the content area excludes the toolbar); such a size is not saved.
        let size = window.contentLayoutRect.size
        guard size.width >= Self.mainMinSize.width, size.height >= Self.mainMinSize.height else { return }
        model.updateLayout(
            windowWidth: Double(size.width),
            windowHeight: Double(size.height)
        )
    }

    func applicationWillTerminate(_ notification: Notification) {
        hotkeyMonitor?.stop()
        overlay?.destroy()
        model?.assistant.shutDown()
        model?.restoreOutputVolume()
        model?.stopFromApplicationQuit()
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        false
    }

    private func configureApplicationMenu() {
        let mainMenu = NSMenu()

        let appItem = NSMenuItem()
        mainMenu.addItem(appItem)
        let appMenu = NSMenu()
        appMenu.addItem(NSMenuItem(title: "About untype", action: #selector(NSApplication.orderFrontStandardAboutPanel(_:)), keyEquivalent: ""))
        appMenu.addItem(.separator())
        let settingsItem = NSMenuItem(title: "Settings…", action: #selector(showSettingsFromMenu), keyEquivalent: ",")
        settingsItem.target = self
        appMenu.addItem(settingsItem)
        appMenu.addItem(.separator())
        appMenu.addItem(NSMenuItem(title: "Hide untype", action: #selector(NSApplication.hide(_:)), keyEquivalent: "h"))
        let hideOthers = NSMenuItem(title: "Hide Others", action: #selector(NSApplication.hideOtherApplications(_:)), keyEquivalent: "h")
        hideOthers.keyEquivalentModifierMask = [.command, .option]
        appMenu.addItem(hideOthers)
        appMenu.addItem(NSMenuItem(title: "Show All", action: #selector(NSApplication.unhideAllApplications(_:)), keyEquivalent: ""))
        appMenu.addItem(.separator())
        appMenu.addItem(NSMenuItem(title: "Quit untype", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q"))
        appItem.submenu = appMenu

        let fileItem = NSMenuItem()
        mainMenu.addItem(fileItem)
        let fileMenu = NSMenu(title: "File")
        fileMenu.addItem(NSMenuItem(title: "Close Window", action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w"))
        fileItem.submenu = fileMenu

        let editItem = NSMenuItem()
        mainMenu.addItem(editItem)
        let editMenu = NSMenu(title: "Edit")
        editMenu.addItem(NSMenuItem(title: "Undo", action: Selector(("undo:")), keyEquivalent: "z"))
        let redo = NSMenuItem(title: "Redo", action: Selector(("redo:")), keyEquivalent: "z")
        redo.keyEquivalentModifierMask = [.command, .shift]
        editMenu.addItem(redo)
        editMenu.addItem(.separator())
        editMenu.addItem(NSMenuItem(title: "Cut", action: #selector(NSText.cut(_:)), keyEquivalent: "x"))
        editMenu.addItem(NSMenuItem(title: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: "c"))
        editMenu.addItem(NSMenuItem(title: "Paste", action: #selector(NSText.paste(_:)), keyEquivalent: "v"))
        editMenu.addItem(NSMenuItem(title: "Select All", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a"))
        editItem.submenu = editMenu

        let windowItem = NSMenuItem()
        mainMenu.addItem(windowItem)
        let windowMenu = NSMenu(title: "Window")
        let transcriptItem = NSMenuItem(title: "Transcript", action: #selector(showTranscriptFromMenu), keyEquivalent: "1")
        transcriptItem.target = self
        windowMenu.addItem(transcriptItem)
        let historyItem = NSMenuItem(title: "History", action: #selector(showHistoryFromMenu), keyEquivalent: "2")
        historyItem.target = self
        windowMenu.addItem(historyItem)
        windowMenu.addItem(.separator())
        windowMenu.addItem(NSMenuItem(title: "Minimize", action: #selector(NSWindow.performMiniaturize(_:)), keyEquivalent: "m"))
        windowItem.submenu = windowMenu
        NSApplication.shared.windowsMenu = windowMenu

        NSApplication.shared.mainMenu = mainMenu
    }
}

@MainActor
private enum UntypeUISessionOwner {
    case manual
    case hotkey
}

private final class HotkeySessionControl: RuntimeAudioGate, @unchecked Sendable {
    private let lock = NSLock()
    private var gateOpen = false
    /// Recent microphone samples while the gate is open, for the overlay trace.
    let waveform = UntypeWaveformBuffer()

    func isOpen() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return gateOpen
    }

    func open() {
        waveform.clear()
        lock.lock()
        gateOpen = true
        lock.unlock()
    }

    func close() {
        lock.lock()
        gateOpen = false
        lock.unlock()
    }

    func observeAudioSamples(_ pcm: Data) {
        guard isOpen() else {
            return
        }
        waveform.append(pcm: pcm, at: ProcessInfo.processInfo.systemUptime)
    }
}

@MainActor
final class UntypeUIModel: ObservableObject {
    @Published var settings: UntypeUISettings
    @Published var sessionState = "idle"
    @Published var captureState = "idle"
    @Published var latestTranscript = ""
    @Published var timeline = UntypeUITimelineState()
    @Published var events: [String] = []
    @Published var isRunning = false
    @Published var hotkeyPressed = false {
        didSet {
            updateMeetingMicrophoneMute()
            if hotkeyPressed != oldValue {
                updateOutputVolumeDuck()
            }
        }
    }
    /// The Mac's sound, lowered while the user dictates to the assistant.
    private var outputVolumeDuck = OutputVolumeDuck()
    @Published var hotkeyMonitorStatus = "disabled"
    @Published var audioStatus = "idle"
    /// Bumped whenever a prompt file changes on disk, so open editors refresh.
    @Published private(set) var promptRevision = 0
    /// Opens the main window at a monitor tab ("transcript", "history", "events").
    var showMainWindow: ((String) -> Void)?
    /// Opens the Settings window, optionally at a tab ("general", "prompts").
    var showSettingsWindow: ((String?) -> Void)?
    /// Selected tab of the Settings window.
    @Published var settingsTab = "general"

    fileprivate var overlay: UntypeOverlayController?
    fileprivate var hotkeyMonitor: UntypeHotkeyMonitor?
    private var pushToActPanel: PushToActPanelController?
    let promptStore = PromptFileStore(directory: PromptFileStore.userDirectory())
    private var promptWatcher: PromptFileWatcher?

    private var runtime: UntypeRuntimeSession?
    private var sessionTask: Task<Void, Never>?
    private var sessionOwner: UntypeUISessionOwner?
    private var hotkeySessionControl: HotkeySessionControl?

    /// Meeting recording (both sides of a call, separate from push-to-talk).
    let meetingRecorder = MeetingRecorder()
    /// The running session takes its audio from the meeting's microphone.
    /// The live transcript of the meeting, for the transcription window.
    let transcriptFeed = MeetingTranscriptFeed()
    /// The action items found in that transcript (plan-080).
    let actionItems = MeetingActionItemsModel()
    var showTranscriptionWindow: (() -> Void)?
    /// The meeting assistant: answers questions about the meeting being
    /// recorded, or the last one (plan-078).
    let assistant = MeetingAssistantModel()
    var showAssistantWindow: (() -> Void)?
    /// Looks for newer releases of untype and installs them (plan-079).
    let updater = UntypeUpdateModel()
    /// Why an update cannot be offered or installed right now (nil: it can).
    var updateBusyReason: String? {
        if meetingRecorder.isRecording || meetingBusy {
            return "A meeting is being recorded."
        }
        if hotkeyPressed {
            return "A dictation is in progress."
        }
        return nil
    }
    /// Whether the assistant window is the one the user types in now.
    var assistantWindowIsKey: (() -> Bool)?
    @Published private(set) var meetingRecording = false
    /// Starting, or saving the transcript after the stop.
    @Published private(set) var meetingBusy = false
    @Published private(set) var lastMeetingFolder: URL?
    /// Listens to the spoken name of a saved meeting.
    let meetingNamer = MeetingNamer()
    private var namingFolder: URL?
    private var namingLLM: LLMConfig?

    /// Today's Outlook meetings (Settings → Meeting recording → "Use my
    /// Outlook calendar"), refreshed every few minutes.
    private(set) var calendarMeetings: [CalendarMeeting] = []
    /// What the calendar is doing, for Settings ("6 meetings today", an error).
    @Published private(set) var calendarStatus = ""
    private var calendarMe: String?
    private var calendarTimer: Timer?
    private var calendarRefreshedAt: Date?
    private var calendarRefreshing = false
    private var reminderQueue = MeetingReminderQueue()
    /// The calendar meeting the current recording was started for (from
    /// the reminder's Record), and when the recording started.
    private var recordingCalendarMeeting: CalendarMeeting?
    private var recordingStartedAt: Date?
    private static let calendarRefreshInterval: TimeInterval = 5 * 60

    /// Microphone samples of the current push-to-talk turn, for the overlay trace.
    var microphoneWaveform: UntypeWaveformBuffer? {
        hotkeySessionControl?.waveform
    }
    private var warmSessionRecycleTask: Task<Void, Never>?
    private var restartWarmSessionAfterStop = false
    private var warmSessionRecycleInFlight = false
    /// The UI is stopping the runtime (release, warm recycle); a press now
    /// cannot use it.
    private var runtimeStopInFlight = false
    /// A press that arrived while `runtimeStopInFlight`: it starts its turn
    /// as soon as the previous one is delivered, instead of being lost.
    private var hotkeyPressQueued = false
    /// When the hotkey went down (system uptime), to tell a tap from a hold.
    private var hotkeyPressedAt: TimeInterval?
    /// A tap started this turn: it records hands-free until Enter (type and
    /// send), the hotkey again (type only) or Esc (discard).
    @Published private(set) var hotkeyHandsFree = false
    /// The turn was finished with Enter: Return is pressed in the field once
    /// its text is delivered.
    private var sendAfterDelivery = false
    private lazy var handsFreeKeys = UntypeReturnEscapeKeyTap { [weak self] confirm in
        dispatchToUI { [weak self] in
            self?.finishHandsFreeTurn(confirm ? .typeAndSend : .discard, source: confirm ? "enter" : "esc")
        }
    }
    /// A Push-to-Act run is reading the selection, showing its pop-up or processing.
    private var selectionHotkeyInFlight = false
    private var lastAudioEventCategory: String?
    private var lastAudioEventLoggedAt = Date.distantPast
    private var workspaceActivationObserver: NSObjectProtocol?
    private var lastExternalFocusedInputApplication: NSRunningApplication?
    private var sessionFocusedInputApplication: NSRunningApplication?
    /// The app the user was in when a turn's text was delivered to the app
    /// the dictation started in; it gets the focus back after delivery.
    private var focusedInputReturnApplication: NSRunningApplication?
    /// Types the current push-to-talk turn into the focused control live.
    private var liveTyper: LiveFocusedInputTyper?
    /// untype is listening to learn the user's voice.
    @Published private(set) var voiceLearnPending = false
    /// The saved sample of the user's voice (nil: not learned yet).
    @Published private(set) var voiceSample: VoiceSample? = UntypeUIModel.savedVoiceSample()
    /// What the learning is doing, or how it ended, for Settings.
    @Published private(set) var voiceLearnStatus = ""
    /// The user's dictionary (plan-073): words speech recognition is told
    /// to expect, and what is written for what it wrote instead.
    @Published private(set) var dictionary: UserDictionary = (try? UserDictionaryStore.load()) ?? .empty
    @Published private(set) var dictionaryStatus = UntypeUIModel.dictionaryFileProblem() ?? ""
    /// The word untype is listening to right now (Teach).
    @Published private(set) var dictionaryTeaching: String?
    /// The dictionary file cannot be read: it is not written over.
    private var dictionaryFileUnreadable = UntypeUIModel.dictionaryFileProblem() != nil
    /// The dictionary the running session was built with.
    private var sessionDictionary = UserDictionary.empty
    private var teachTranscript = LiveTranscriptText()
    /// The voice-filter mode the running session was built with.
    private var sessionVoiceFilter: SonioxVoiceFilterMode?
    /// The sentence around the caret at press time (see `SentenceAnchor`).
    private var sentenceAnchor: SentenceAnchor?
    /// Where this turn's text goes, to read it back when the turn ends: the
    /// user may edit it in the field while dictating (plan-071).
    private var turnFieldAnchor: TurnFieldAnchor?
    /// The turn's text was edited in the field and is what the model
    /// processed: the delivery replaces it there.
    private var replacesEditedFieldText = false
    /// Refine, Translate or Ask processes this turn's text (the field was
    /// asked for it).
    private var turnTextIsProcessed = false
    private let warmSessionRecycleNanoseconds: UInt64 = 5 * 60 * 1_000_000_000
    /// Per-turn inputs (the selected text) and the Ask conversation; both
    /// outlive the per-turn runtimes, which read them.
    private let turnContext = UntypeTurnContext()
    /// The ⌘C selection read of this turn; it restores the clipboard, so the
    /// screenshot is copied only after it.
    private var selectionCopyTask: Task<Void, Never>?
    private let askConversation = AskConversation()
    /// Session and diagnostic events, persisted (see `UntypeEventLogFile`).
    private let eventLogFile = UntypeEventLogFile(url: UntypeEventLogFile.userFile())
    /// Re-warm after the hotkey runtime ended on its own (the provider closed
    /// the socket, a network or microphone error); `WarmSessionRecovery` sets
    /// the backoff.
    private var warmSessionRewarmTask: Task<Void, Never>?
    private var warmSessionRewarmAttempts = 0
    private var warmSessionListeningSince: Date?
    private let audioEventInterval: TimeInterval = 2

    init() {
        let result = UntypeUISettingsStore.loadForUI()
        settings = result.settings
        if let errorMessage = result.errorMessage {
            appendEvent("diagnostic.warning: \(errorMessage)")
        }
        installFocusedInputApplicationTracker()
        installPromptWatcher()
    }

    /// Session-shaping settings (provider, protocol mode, LLM, hotkey) can be
    /// changed while idle or while the hotkey session is only warm; `update`
    /// restarts the warm session. They stay locked during a push-to-talk turn
    /// and during a manual session.
    var canReshapeSession: Bool {
        !isRunning || (sessionOwner == .hotkey && captureState == "warm" && !hotkeyPressed)
    }

    private func installPromptWatcher() {
        let watcher = PromptFileWatcher(store: promptStore) { [weak self] names in
            self?.promptFilesChanged(names)
        }
        watcher.start()
        promptWatcher = watcher
    }

    /// Hot reload: sessions read the prompts when they start, so an idle warm
    /// push-to-talk session is recycled at once and the next turn uses the new
    /// prompts. A turn in progress is never interrupted — the warm session is
    /// restarted after release anyway and re-reads the prompts then.
    private func promptFilesChanged(_ names: [String]) {
        promptRevision += 1
        appendEvent("prompts.reloaded: \(names.joined(separator: ", "))")
        if sessionOwner == .hotkey, runtime != nil, captureState == "warm", !hotkeyPressed {
            appendEvent("diagnostic.info: [untype] restarting warm push-to-talk session to apply the prompts")
            stopHotkeyWarmSession(restartAfterStop: true)
        } else if sessionOwner == .manual {
            appendEvent("diagnostic.info: [untype] the running session keeps its prompts; they apply from the next session")
        }
    }

    func configureHotkeyServices() {
        hotkeyMonitor?.configure(settings: settings)
        reconcileHotkeyWarmSession()
    }

    private func installFocusedInputApplicationTracker() {
        rememberFocusedInputCandidate(NSWorkspace.shared.frontmostApplication)
        workspaceActivationObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification,
            object: nil,
            queue: .main
        ) { [weak self] notification in
            guard let application = notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication else {
                return
            }
            Task { @MainActor [weak self] in
                self?.rememberFocusedInputCandidate(application)
            }
        }
    }

    private func rememberFocusedInputCandidate(_ application: NSRunningApplication?) {
        // untype itself (its assistant window) is never the app to go back to.
        guard let application, isExternalFocusedInputApplication(application),
              application.processIdentifier != ProcessInfo.processInfo.processIdentifier else {
            return
        }
        lastExternalFocusedInputApplication = application
    }

    private func captureFocusedInputTarget(reason: String) {
        guard settings.focusedInput else {
            sessionFocusedInputApplication = nil
            return
        }
        let frontmost = NSWorkspace.shared.frontmostApplication
        rememberFocusedInputCandidate(frontmost)
        sessionFocusedInputApplication = isExternalFocusedInputApplication(frontmost)
            ? frontmost
            : lastExternalFocusedInputApplication
        if let name = sessionFocusedInputApplication?.localizedName {
            appendEvent("diagnostic.info: [untype] focused-input target captured: \(name) (\(reason))")
        }
    }

    /// Reads the selection of the app in front before anything is typed
    /// (typing would replace it). Accessibility always (no side effects);
    /// the ⌘C fallback only with the Selection operator on. Live typing is
    /// held meanwhile. Only the length is logged, never the text.
    private func captureSelectedText() {
        let frontmost = NSWorkspace.shared.frontmostApplication
        guard isExternalFocusedInputApplication(frontmost) else {
            return
        }
        switch SelectedTextReader.readAccessibility() {
        case .selected(let text):
            applyCapturedSelection(text, via: "accessibility")
        case .nothingSelected:
            captureSentenceAroundCaret(in: frontmost)
        case .unsupported:
            // No readable selection; the control may still report its text
            // and caret.
            captureSentenceAroundCaret(in: frontmost)
            guard settings.selection else {
                return
            }
            liveTyper?.hold()
            selectionCopyTask = Task { @MainActor [weak self] in
                let text = await SelectedTextReader.readByCopying()
                self?.applyCapturedSelection(text, via: "copy")
            }
        }
    }

    /// Screenshot operator: captures the front window of the app in front
    /// for this turn and copies it to the clipboard. The turn waits for the
    /// capture before its LLM call; a failure is logged and the turn is not
    /// sent to the LLM.
    private func captureWindowScreenshot() {
        guard settings.screenshot else {
            return
        }
        let frontmost = NSWorkspace.shared.frontmostApplication
        guard let app = frontmost, isExternalFocusedInputApplication(app) else {
            appendEvent("diagnostic.warning: [untype] screenshot: no app window in front to capture")
            return
        }
        let selectionCopy = selectionCopyTask
        turnContext.setScreenshotCapture(Task { @MainActor [weak self] in
            let screenshot = await self?.captureScreenshot(of: app)
            // The ⌘C selection read restores the clipboard when it finishes.
            await selectionCopy?.value
            if let screenshot {
                self?.copyScreenshotToClipboard(screenshot)
            }
            return screenshot
        })
    }

    /// Window text operator: reads the text of the front window of the app
    /// in front for this turn (off the main thread; the turn waits for it
    /// before its LLM call). A failure is logged and the turn is not sent
    /// to the LLM. Only the length is logged, never the text.
    private func captureWindowText() {
        guard settings.windowText else {
            return
        }
        let frontmost = NSWorkspace.shared.frontmostApplication
        guard let app = frontmost, isExternalFocusedInputApplication(app) else {
            appendEvent("diagnostic.warning: [untype] window text: no app window in front to read")
            return
        }
        let pid = app.processIdentifier
        let name = app.localizedName ?? "the active app"
        let modelBox = WeakUntypeUIModelBox(self)
        turnContext.setWindowTextCapture(Task.detached {
            let started = Date()
            do {
                let captured = try WindowTextCapture.capture(pid: pid, appName: name)
                let milliseconds = Int(Date().timeIntervalSince(started) * 1000)
                dispatchToUI { [modelBox] in
                    modelBox.model?.appendEvent("diagnostic.info: [untype] window text captured (\(name), \(captured.text.count) characters\(captured.truncated ? ", cut at the limit" : ""), \(milliseconds) ms)")
                }
                return captured
            } catch {
                let message = error.localizedDescription
                dispatchToUI { [modelBox] in
                    modelBox.model?.appendEvent("diagnostic.warning: [untype] window text: \(message)")
                }
                return nil
            }
        })
    }

    /// nil (logged) when the window could not be captured.
    private func captureScreenshot(of app: NSRunningApplication) async -> WindowScreenshot? {
        let name = app.localizedName ?? "the active app"
        do {
            let screenshot = try await WindowScreenshotCapture.capture(pid: app.processIdentifier, appName: name)
            let image = screenshot.image
            appendEvent("diagnostic.info: [untype] screenshot captured (\(name), \(image.pixelWidth)×\(image.pixelHeight), \(image.data.count / 1024) KB)")
            return screenshot
        } catch {
            appendEvent("diagnostic.warning: [untype] screenshot: \(error.localizedDescription)")
            return nil
        }
    }

    private func copyScreenshotToClipboard(_ screenshot: WindowScreenshot) {
        do {
            try WindowScreenshotCapture.copyToClipboard(screenshot)
            appendEvent("diagnostic.info: [untype] screenshot copied to the clipboard")
        } catch {
            appendEvent("diagnostic.warning: [untype] screenshot: \(error.localizedDescription)")
        }
    }

    private func applyCapturedSelection(_ text: String?, via method: String) {
        turnContext.setSelection(text)
        if let text, settings.selection {
            appendEvent("diagnostic.info: [untype] selected text captured (\(text.count) characters, \(method), \(settings.selectionRole))")
            if settings.selectionRoleValue == .context, settings.focusedInput {
                // Context: the result goes after the selection, not over it.
                SelectedTextReader.collapseSelectionToEnd()
            }
        } else if settings.selection, method == "copy" {
            appendEvent("diagnostic.info: [untype] no selected text found")
        }
        liveTyper?.resume()
    }

    /// Dictation in the middle of a sentence: remembers the sentence around
    /// the caret, so Refine processes the whole sentence and the result
    /// replaces it. Only lengths are logged, never the text.
    private func captureSentenceAroundCaret(in app: NSRunningApplication?) {
        guard settings.focusedInput, let app else {
            return
        }
        let anchor: SentenceAnchor
        switch SentenceAnchor.capture(in: app) {
        case .captured(let captured):
            anchor = captured
        case .notCaptured(let reason):
            appendEvent("diagnostic.info: [untype] sentence around the cursor not captured: \(reason)")
            return
        }
        sentenceAnchor = anchor
        turnContext.setSentence(anchor.span)
        appendEvent("diagnostic.info: [untype] sentence around the cursor captured (\(anchor.span.before.count) characters before, \(anchor.span.after.count) after)")
    }

    /// Called by focused-input delivery with the final (processed) text.
    /// When that text is a whole sentence (the dictation refined with the
    /// sentence around the caret), selects the sentence in the field so the
    /// insertion replaces it. When the sentence cannot be selected, the
    /// dictation part alone is delivered instead.
    func prepareSentenceDelivery(_ text: String) async -> SentenceDeliveryPlan {
        if replacesEditedFieldText {
            // The model processed the turn's text as the user left it in
            // the field: the result replaces it there.
            replacesEditedFieldText = false
            guard let anchor = turnFieldAnchor else {
                return .notUsed
            }
            await liveTyper?.flush()
            let replacement = await anchor.replace(with: text)
            liveTyper?.discard()
            switch replacement {
            case .selected(let method):
                appendEvent("diagnostic.info: [untype] the edited text in the field is replaced with the processed text (selected with \(method))")
                return .regionSelected
            case .typed:
                appendEvent("diagnostic.info: [untype] the edited text in the \(anchor.name) was erased and the processed text typed")
                return .typed
            case .paste(let rest):
                appendEvent("diagnostic.info: [untype] the edited text in the \(anchor.name) was erased; the processed text has a line break and is pasted")
                return .paste(rest)
            case .failed(let reason):
                noteEditedTextLeft(reason)
                return .untouched(reason)
            }
        }
        guard let dictation = turnContext.takeSentenceDelivery() else {
            return .notUsed
        }
        let anchor = sentenceAnchor
        sentenceAnchor = nil
        if let anchor {
            // Every live keystroke must have landed in the field first.
            await liveTyper?.flush()
            var length = anchor.valueLength()
            for _ in 0..<6 {
                try? await Task.sleep(for: .milliseconds(50))
                let next = anchor.valueLength()
                if next == length {
                    break
                }
                length = next
            }
            switch await anchor.selectRegion() {
            case .selected(let method):
                liveTyper?.discard()
                appendEvent("diagnostic.info: [untype] the sentence around the cursor is replaced with the refined sentence (selected with \(method))")
                return .regionSelected
            case .failed(let reason):
                appendEvent("diagnostic.info: [untype] sentence not selected: \(reason)")
            }
        }
        if let part = anchor?.span.dictationOnly(from: text) {
            appendEvent("diagnostic.warning: [untype] the sentence around the cursor could not be selected in the field; only the dictated part is delivered")
            return .dictationOnly(part)
        }
        appendEvent("diagnostic.warning: [untype] the sentence around the cursor could not be selected in the field; the dictation is delivered as spoken")
        return .dictationOnly(dictation)
    }

    /// Live typing needs focused-input delivery on and an external app in
    /// front at press time; that app is the only one ever typed into.
    private func startLiveTyping() {
        liveTyper = nil
        guard settings.focusedInput else {
            return
        }
        let frontmost = NSWorkspace.shared.frontmostApplication
        guard let frontmost, isExternalFocusedInputApplication(frontmost) else {
            return
        }
        liveTyper = LiveFocusedInputTyper(targetPID: frontmost.processIdentifier)
        turnFieldAnchor = TurnFieldAnchor.capture(in: frontmost)
        appendEvent("diagnostic.info: [untype] the dictated text can\(turnFieldAnchor.map { " be read back from the field (\($0.name))" } ?? "not be read back from the field")")
    }

    /// Called before a turn's text is processed: the turn's text as it
    /// stands in the field, when the user changed it or moved the caret
    /// while dictating (plan-071). nil: the field holds what was dictated,
    /// or the field cannot tell. Only lengths are logged, never the text.
    func editedTurnText() async -> String? {
        replacesEditedFieldText = false
        turnTextIsProcessed = true
        // In another app the live text is not up to date; the delivery
        // brings the app back and writes it the regular way.
        guard sessionOwner == .hotkey, let typer = liveTyper, !typer.typedText.isEmpty, typer.isTargetFrontmost else {
            return nil
        }
        await typer.flush()
        var reading: TurnFieldReading = .notFollowed("the field cannot be read")
        if let anchor = turnFieldAnchor {
            // The last keystrokes may still be on their way into the field:
            // read until it holds what was typed, or stops changing.
            reading = anchor.read(typed: typer.typedText, userTouched: typer.userTouchedField)
            var unchanged = 0
            for _ in 0..<12 where reading != .asTyped && unchanged < 2 {
                try? await Task.sleep(for: .milliseconds(50))
                let next = anchor.read(typed: typer.typedText, userTouched: typer.userTouchedField)
                unchanged = next == reading ? unchanged + 1 : 0
                reading = next
            }
            switch reading {
            case .asTyped:
                typer.fieldConfirmedAsTyped()
                return nil
            case .edited(let text):
                replacesEditedFieldText = true
                appendEvent("diagnostic.info: [untype] the text was edited in the field during the dictation: the field's text is processed (\(anchor.name), \(text.count) characters; \(typer.typedText.count) were dictated)")
                return text
            case .notFollowed(let reason):
                appendEvent("diagnostic.info: [untype] the dictated text was not read back from the field: \(reason)")
            }
        }
        // A field that cannot be read: what the keys tell.
        if case .edited(let text) = typer.readingFromKeys {
            appendEvent("diagnostic.info: [untype] the text was typed over during the dictation: the text as typed is processed (\(text.count) characters; \(typer.typedText.count) were dictated)")
            return text
        }
        return nil
    }

    /// The edited text in the field could not be replaced: it stays as the
    /// user left it, and the overlay says so.
    private func noteEditedTextLeft(_ reason: String) {
        appendEvent("diagnostic.warning: [untype] the text edited during the dictation was left as it is in the field: \(reason)")
        overlay?.showNotice("Edited by hand: left as it is", seconds: 3)
    }

    /// Called by focused-input delivery with the final (processed) text:
    /// edits the live text in place when this turn was typed live.
    func reconcileLiveInput(_ text: String) async -> LiveInputReconciliation {
        guard let liveTyper else {
            return .notLive
        }
        let reconciliation = await liveTyper.reconcile(with: text)
        if case .untouched(let reason) = reconciliation {
            guard turnTextIsProcessed else {
                // Nothing processed the text: the field as the user has it
                // is the result.
                appendEvent("diagnostic.info: [untype] the text was edited by hand during the dictation and nothing processes it: the field is left as it is")
                return .completed
            }
            noteEditedTextLeft(reason)
        }
        return reconciliation
    }

    /// Before a turn's text is delivered: makes sure the right app is in
    /// front. A push-to-talk turn goes to the app it started in, even when
    /// the user moved to another app meanwhile; that other app is returned,
    /// to get the focus back after delivery (`finishFocusedInputDelivery`).
    /// Returns whether an app was activated (the caller waits for it).
    @discardableResult
    func prepareFocusedInputDelivery() -> Bool {
        focusedInputReturnApplication = nil
        guard settings.focusedInput else {
            return false
        }
        let frontmost = NSWorkspace.shared.frontmostApplication
        rememberFocusedInputCandidate(frontmost)
        if sessionOwner == .hotkey,
           let origin = sessionFocusedInputApplication,
           isExternalFocusedInputApplication(origin) {
            if frontmost?.processIdentifier == origin.processIdentifier {
                return false
            }
            let name = origin.localizedName ?? "external app"
            guard origin.activate(options: []) else {
                appendEvent("diagnostic.warning: [untype] could not bring back the app the dictation started in: \(name)")
                return false
            }
            if isExternalFocusedInputApplication(frontmost) {
                focusedInputReturnApplication = frontmost
            }
            appendEvent("diagnostic.info: [untype] focused-input target brought back (dictation started there): \(name)")
            return true
        }
        if isExternalFocusedInputApplication(frontmost) {
            return false
        }
        guard let target = sessionFocusedInputApplication ?? lastExternalFocusedInputApplication,
              isExternalFocusedInputApplication(target)
        else {
            appendEvent("diagnostic.warning: [untype] focused-input target unavailable; focus the target edit control before releasing push-to-talk")
            return false
        }
        let activated = target.activate(options: [.activateAllWindows])
        if activated {
            appendEvent("diagnostic.info: [untype] focused-input target restored: \(target.localizedName ?? "external app")")
        } else {
            appendEvent("diagnostic.warning: [untype] could not restore focused-input target: \(target.localizedName ?? "external app")")
        }
        return activated
    }

    /// Whether the app a push-to-talk turn started in is in front.
    var focusedInputOriginIsFrontmost: Bool {
        guard let origin = sessionFocusedInputApplication else {
            return true
        }
        return NSWorkspace.shared.frontmostApplication?.processIdentifier == origin.processIdentifier
    }

    /// After delivery: a turn finished with Enter gets Return pressed in the
    /// field (sending the message), then the app the user had moved to gets
    /// the focus back.
    func finishFocusedInputDelivery(delivered: Bool) {
        if sendAfterDelivery {
            sendAfterDelivery = false
            if delivered, focusedInputOriginIsFrontmost {
                LiveKeyboardPoster.postReturn()
                appendEvent("diagnostic.info: [untype] Return pressed after delivery (turn finished with Enter)")
            } else {
                appendEvent("diagnostic.warning: [untype] Return not pressed: the text was not delivered to the app the dictation started in")
            }
        }
        guard let application = focusedInputReturnApplication else {
            return
        }
        focusedInputReturnApplication = nil
        guard !application.isTerminated else {
            return
        }
        if application.activate(options: []) {
            appendEvent("diagnostic.info: [untype] focus returned to \(application.localizedName ?? "the app in use")")
        }
    }

    private func isExternalFocusedInputApplication(_ application: NSRunningApplication?) -> Bool {
        guard let application else {
            return false
        }
        if application.processIdentifier == ProcessInfo.processInfo.processIdentifier {
            // untype's own windows are not a place to dictate into, except
            // the assistant window: its question field takes dictation like
            // any other app's field (plan-078).
            return assistantWindowIsKey?() ?? false
        }
        return !application.isTerminated
    }

    func update(_ patch: UntypeUISettingsPatch) {
        do {
            let previous = settings
            settings = try settings.merged(patch).refreshingCredentialStatus()
            try UntypeUISettingsStore.save(settings)
            if UntypeUISettings.hotkeyMonitorConfigurationChanged(previous: previous, next: settings) {
                hotkeyMonitor?.configure(settings: settings)
            }
            applyRuntimeOperatorChanges(previous: previous, next: settings)
            reconcileHotkeyWarmSession(restartExistingHotkeySession: !isProtocolSwitchOnlyChange(previous: previous, next: settings))
            overlay?.refreshOperators()
            appendEvent("config.saved: settings updated")
        } catch {
            appendEvent("diagnostic.warning: \(error.localizedDescription)")
        }
    }

    func updateLayout(
        windowWidth: Double? = nil,
        windowHeight: Double? = nil,
        monitorSidebarExpanded: Bool? = nil,
        settingsExpanded: Bool? = nil,
        selectedMonitorTab: String? = nil,
        selectedEventsFilter: String? = nil,
        compactWindow: Bool? = nil,
        appearance: String? = nil,
        overlayAlwaysVisible: Bool? = nil
    ) {
        do {
            settings = try settings.merged(UntypeUISettingsPatch(
                windowWidth: windowWidth,
                windowHeight: windowHeight,
                monitorSidebarExpanded: monitorSidebarExpanded,
                settingsExpanded: settingsExpanded,
                selectedMonitorTab: selectedMonitorTab,
                selectedEventsFilter: selectedEventsFilter,
                compactWindow: compactWindow,
                appearance: appearance,
                overlayAlwaysVisible: overlayAlwaysVisible
            ))
            try UntypeUISettingsStore.save(settings)
            overlay?.refreshTheme()
            if overlayAlwaysVisible != nil {
                overlay?.applyAlwaysVisible()
            }
        } catch {
            appendEvent("diagnostic.warning: \(error.localizedDescription)")
        }
    }

    /// The pin on an overlay chip: pinned chips are the ones the idle
    /// overlay shows at rest.
    func togglePinnedOperator(_ letter: String) {
        var pinned = settings.pinnedOperators
        if let index = pinned.firstIndex(of: letter) {
            pinned.remove(at: index)
        } else {
            pinned.append(letter)
        }
        do {
            settings = try settings.merged(UntypeUISettingsPatch(pinnedOperators: pinned))
            try UntypeUISettingsStore.save(settings)
            overlay?.refreshOperators()
        } catch {
            appendEvent("diagnostic.warning: \(error.localizedDescription)")
        }
    }

    /// Settings → Speech → Only my voice. The warm push-to-talk session is
    /// restarted so the next turn uses the new values.
    func setVoiceFilterPreferences(_ voiceFilter: VoiceFilterPreferences) {
        do {
            settings = try settings.merged(UntypeUISettingsPatch(voiceFilter: voiceFilter))
            try UntypeUISettingsStore.save(settings)
            appendEvent("config.saved: only my voice \(voiceFilter.isOn ? "on" : "off")")
            alignVoiceFilter()
        } catch {
            appendEvent("diagnostic.warning: \(error.localizedDescription)")
        }
    }

    // MARK: Dictionary

    /// Seconds untype listens to one dictionary word (Teach).
    static let dictionaryTeachSeconds = 4

    private static func dictionaryFileProblem() -> String? {
        do {
            _ = try UserDictionaryStore.load()
            return nil
        } catch {
            return error.localizedDescription
        }
    }

    /// Stores a changed dictionary and has the next dictation use it.
    /// Words are never logged, only how many there are.
    private func saveDictionary(_ changed: UserDictionary, status: String) {
        guard !dictionaryFileUnreadable else {
            dictionaryStatus = UntypeUIModel.dictionaryFileProblem() ?? "The dictionary file cannot be read."
            return
        }
        do {
            try UserDictionaryStore.save(changed)
            dictionary = changed
            dictionaryStatus = status
            appendEvent("config.saved: dictionary (\(changed.entries.count) words, \(changed.entries.reduce(0) { $0 + $1.heardAs.count }) heard forms)")
            alignDictionary()
        } catch {
            dictionaryStatus = "The dictionary could not be saved: \(error.localizedDescription)"
            appendEvent("diagnostic.warning: [untype] dictionary: \(error.localizedDescription)")
        }
    }

    func addDictionaryWord(_ raw: String) -> Bool {
        var changed = dictionary
        do {
            try changed.add(raw)
        } catch {
            dictionaryStatus = error.localizedDescription
            return false
        }
        saveDictionary(changed, status: "Added. Press Teach and say it, so untype also learns how it is heard.")
        return dictionary == changed
    }

    func removeDictionaryWord(_ term: String) {
        var changed = dictionary
        changed.remove(term)
        saveDictionary(changed, status: "")
    }

    func removeDictionaryHeardForm(_ heard: String, of term: String) {
        var changed = dictionary
        changed.removeHeard(heard, for: term)
        saveDictionary(changed, status: "")
    }

    /// Restarts the warm push-to-talk session when it was built with an
    /// older dictionary; never during a turn.
    private func alignDictionary(attempt: Int = 0) {
        guard sessionOwner == .hotkey, runtime != nil, sessionDictionary != dictionary else {
            return
        }
        if !hotkeyPressed, !runtimeStopInFlight, captureState == "warm" {
            recycleWarmSession()
            return
        }
        guard attempt < 120 else {
            return
        }
        Task { [weak self] in
            try? await Task.sleep(nanoseconds: 500_000_000)
            self?.alignDictionary(attempt: attempt + 1)
        }
    }

    /// Listens now, for a few seconds, to the user saying one dictionary
    /// word: a push-to-talk turn untype starts and discards itself. What
    /// speech recognition writes for it, when it is not the word, is stored
    /// as a way the word is heard.
    func teachDictionaryWord(_ term: String) {
        guard dictionaryTeaching == nil, !voiceLearnPending else {
            return
        }
        guard settings.hotkeyEnabled, sessionOwner != .manual, !hotkeyPressed else {
            dictionaryStatus = settings.hotkeyEnabled
                ? "Finish the current dictation or session first, then press Teach."
                : "Enable push-to-talk first (Settings → Push-to-Talk)."
            return
        }
        dictionaryTeaching = term
        dictionaryStatus = "Preparing…"
        appendEvent("diagnostic.info: [untype] dictionary: listening to a word")
        alignDictionary()
        Task { [weak self] in
            // The warm session must know the current dictionary first.
            var ready = false
            for _ in 0..<40 {
                try? await Task.sleep(nanoseconds: 250_000_000)
                guard let self, self.dictionaryTeaching == term else {
                    return
                }
                if self.sessionDictionary == self.dictionary, self.captureState == "warm", self.runtime != nil, !self.hotkeyPressed {
                    ready = true
                    break
                }
            }
            guard let self else {
                return
            }
            guard ready else {
                self.finishDictionaryTeaching(status: "Could not start listening. Try again.")
                return
            }
            self.teachTranscript = LiveTranscriptText()
            self.startHotkeySession(source: "word-teach")
            for left in stride(from: Self.dictionaryTeachSeconds, to: 0, by: -1) {
                self.dictionaryStatus = "Listening: say “\(term)” now… \(left)"
                try? await Task.sleep(nanoseconds: 1_000_000_000)
            }
            // The last words may still be on their way.
            try? await Task.sleep(nanoseconds: 700_000_000)
            let heard = self.teachTranscript.text
            if self.hotkeyPressed {
                self.discardHotkeySession(source: "word-teach")
            }
            self.noteDictionaryHeard(heard, for: term)
        }
    }

    private func finishDictionaryTeaching(status: String) {
        dictionaryTeaching = nil
        dictionaryStatus = status
    }

    private func noteDictionaryHeard(_ heard: String, for term: String) {
        let cleaned = UserDictionary.cleanedHeard(heard)
        let words = cleaned.split(separator: " ").count
        guard !cleaned.isEmpty else {
            appendEvent("diagnostic.info: [untype] dictionary: nothing was heard")
            finishDictionaryTeaching(status: "Nothing was heard. Press Teach and say the word.")
            return
        }
        guard words <= max(4, term.split(separator: " ").count + 3) else {
            appendEvent("diagnostic.info: [untype] dictionary: more than a word was heard (\(words) words)")
            finishDictionaryTeaching(status: "More than the word was heard. Press Teach and say only “\(term)”.")
            return
        }
        var changed = dictionary
        let result = changed.noteHeard(cleaned, for: term)
        dictionaryTeaching = nil
        switch result {
        case .correct:
            appendEvent("diagnostic.info: [untype] dictionary: the word was heard correctly")
            dictionaryStatus = "“\(term)” was heard correctly."
        case .added(let form):
            saveDictionary(changed, status: "Heard as “\(form)”. From now on untype writes “\(term)” for it.")
        case .known(let form):
            dictionaryStatus = "Heard as “\(form)”, which untype already writes as “\(term)”."
        case .takenBy(let other):
            dictionaryStatus = "Heard as “\(cleaned)”, which already stands for “\(other)”."
        }
    }

    /// Seconds untype listens to learn the user's voice.
    static let voiceLearnSeconds = 8

    /// The voice sample on disk; a file that cannot be read counts as not
    /// learned (the session start says so in the event log).
    private static func savedVoiceSample() -> VoiceSample? {
        (try? VoiceSampleStore.load()) ?? nil
    }

    /// Listens now, for a few seconds, to take a sample of the user's
    /// voice: a push-to-talk turn untype starts and ends itself, whose text is
    /// not delivered anywhere.
    func learnVoiceLevel() {
        guard !voiceLearnPending else {
            return
        }
        guard settings.hotkeyEnabled, sessionOwner != .manual, !hotkeyPressed else {
            voiceLearnStatus = settings.hotkeyEnabled
                ? "Finish the current dictation or session first, then press Learn."
                : "Enable push-to-talk first (Settings → Push-to-Talk)."
            return
        }
        voiceLearnPending = true
        voiceLearnStatus = "Preparing…"
        appendEvent("diagnostic.info: [untype] only my voice: learning your voice")
        alignVoiceFilter()
        Task { [weak self] in
            // The warm session restarts in learning mode first.
            var ready = false
            for _ in 0..<40 {
                try? await Task.sleep(nanoseconds: 250_000_000)
                guard let self, self.voiceLearnPending else {
                    return
                }
                if self.sessionVoiceFilter == .learn, self.captureState == "warm", self.runtime != nil, !self.hotkeyPressed {
                    ready = true
                    break
                }
            }
            guard let self else {
                return
            }
            guard ready else {
                self.finishVoiceLearning("Could not start listening. Try again.")
                return
            }
            self.startHotkeySession(source: "voice-learn")
            for left in stride(from: Self.voiceLearnSeconds, to: 0, by: -1) {
                self.voiceLearnStatus = "Listening: read a sentence aloud now… \(left)"
                try? await Task.sleep(nanoseconds: 1_000_000_000)
            }
            self.voiceLearnStatus = "Measuring…"
            if self.hotkeyPressed {
                self.discardHotkeySession(source: "voice-learn")
            }
            // The sample arrives when the stream has stopped.
            try? await Task.sleep(nanoseconds: 5_000_000_000)
            if self.voiceLearnPending {
                self.finishVoiceLearning("No speech was heard. Try again.")
            }
        }
    }

    private func finishVoiceLearning(_ status: String) {
        voiceLearnPending = false
        voiceLearnStatus = status
        appendEvent("diagnostic.info: [untype] only my voice: \(status)")
        alignVoiceFilter()
    }

    /// How the next session treats other voices; nil: all are transcribed.
    private func wantedVoiceFilter() -> SonioxVoiceFilterMode? {
        guard settings.provider == STTProvider.soniox.rawValue else {
            return nil
        }
        if voiceLearnPending {
            return .learn
        }
        guard settings.voiceFilter.isOn, let voiceSample else {
            return nil
        }
        return .filter(sample: voiceSample)
    }

    /// Restarts the warm push-to-talk session when it was built for another
    /// voice-filter mode; never during a turn.
    private func alignVoiceFilter(attempt: Int = 0) {
        guard sessionOwner == .hotkey, runtime != nil, sessionVoiceFilter != wantedVoiceFilter() else {
            return
        }
        if !hotkeyPressed, !runtimeStopInFlight, captureState == "warm" {
            recycleWarmSession()
            return
        }
        guard attempt < 120 else {
            return
        }
        Task { [weak self] in
            try? await Task.sleep(nanoseconds: 500_000_000)
            self?.alignVoiceFilter(attempt: attempt + 1)
        }
    }

    fileprivate func handleVoiceFilterEvent(_ event: VoiceFilterEvent) {
        switch event {
        case .summary(let text):
            appendEvent("diagnostic.info: [untype] \(text)")
        case .learned(let sample, let words):
            guard voiceLearnPending else {
                return
            }
            do {
                try VoiceSampleStore.save(sample)
            } catch {
                finishVoiceLearning("The voice sample could not be saved: \(error.localizedDescription)")
                return
            }
            voiceSample = sample
            let seconds = String(format: "%.1f", sample.seconds)
            appendEvent("diagnostic.info: [untype] only my voice: a \(seconds) s sample of your voice was saved (from \(words) pieces of words)")
            overlay?.showNotice("Voice learned", seconds: 2)
            finishVoiceLearning("Learned: a \(seconds) s sample of your voice is saved.")
        case .notLearned(let words):
            guard voiceLearnPending else {
                return
            }
            finishVoiceLearning(words > 0
                ? "Too little speech was heard (\(words) pieces). Read a full sentence and try again."
                : "No speech was heard. Check the microphone and try again.")
        }
    }

    /// Settings → Push-to-Talk → Hands-free. Nothing is reconfigured; the
    /// next hands-free turn uses the new values.
    func setHandsFreePreferences(_ handsFree: HandsFreePreferences) {
        do {
            settings = try settings.merged(UntypeUISettingsPatch(handsFree: handsFree))
            try UntypeUISettingsStore.save(settings)
            appendEvent("config.saved: hands-free settings")
        } catch {
            appendEvent("diagnostic.warning: \(error.localizedDescription)")
        }
    }

    /// Settings → Meetings. Nothing else is
    /// reconfigured; the next meeting uses the new values.
    func setMeetingPreferences(_ meeting: MeetingPreferences) {
        do {
            settings = try settings.merged(UntypeUISettingsPatch(meeting: meeting))
            try UntypeUISettingsStore.save(settings)
            overlay?.refreshOperators()
            updateMeetingMicrophoneMute()
            appendEvent("config.saved: meeting recording settings")
        } catch {
            appendEvent("diagnostic.warning: \(error.localizedDescription)")
        }
    }

    /// Saves where the user dragged the overlay (nil: back to the default
    /// place). Layout only: nothing is reconfigured.
    func setOverlayPosition(_ position: UntypeOverlayPosition?) {
        do {
            settings = try settings.merged(UntypeUISettingsPatch(
                overlayPosition: position,
                resetOverlayPosition: position == nil
            ))
            try UntypeUISettingsStore.save(settings)
            appendEvent("config.saved: overlay position \(position.map { "set to \(Int($0.x)),\(Int($0.y))" } ?? "reset")")
        } catch {
            appendEvent("diagnostic.warning: \(error.localizedDescription)")
        }
    }

    /// Settings → General → Reset: the overlay goes back to the bottom
    /// centre.
    func resetOverlayPosition() {
        overlay?.resetPosition()
    }

    /// Saves the Push-to-Act choices so the pop-up opens with them next
    /// time. They are Push-to-Act's own and never touch the push-to-talk
    /// operators, so nothing is reconfigured and the warm session stays.
    private func rememberPushToActChoice(_ choice: PushToActChoice) {
        let preferences = choice.preferences
        guard settings.pushToAct != preferences else {
            return
        }
        do {
            settings = try settings.merged(UntypeUISettingsPatch(pushToAct: preferences))
            try UntypeUISettingsStore.save(settings)
            appendEvent("config.saved: push-to-act choices remembered")
        } catch {
            appendEvent("diagnostic.warning: \(error.localizedDescription)")
        }
    }

    func refreshCredentials() {
        settings = settings.refreshingCredentialStatus()
    }

    /// Current values of the editable credentials in ~/.tool-agents/untype/.env
    /// (user-level file only; cwd `.env` and shell values are not shown).
    func loadCredentialValues() -> [String: String] {
        let values = (try? DotenvEditor.read(DotenvEditor.userEnvURL())) ?? [:]
        return values.filter { DotenvEditor.editableKeys.contains($0.key) }
    }

    /// Writes the given credentials into ~/.tool-agents/untype/.env (empty
    /// values unset the key) and refreshes the credential status. Values are
    /// never logged; only the affected key names reach the event log.
    func saveCredentials(_ values: [String: String]) throws {
        let allowed = values.filter { DotenvEditor.editableKeys.contains($0.key) }
        try DotenvEditor.upsert(allowed, into: DotenvEditor.userEnvURL())
        refreshCredentials()
        let set = allowed.filter { !$0.value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }.keys.sorted()
        let cleared = allowed.filter { $0.value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }.keys.sorted()
        var parts: [String] = []
        if !set.isEmpty { parts.append("set \(set.joined(separator: ", "))") }
        if !cleared.isEmpty { parts.append("cleared \(cleared.joined(separator: ", "))") }
        appendEvent("credentials.saved: \(parts.joined(separator: "; ")) -> ~/.tool-agents/untype/.env")
    }

    func startManualSession() {
        stopHotkeyWarmSession(restartAfterStop: false)
        if runtime == nil, sessionOwner == nil {
            captureFocusedInputTarget(reason: "manual-session")
            startSession(owner: .manual)
        }
    }

    func stopManualSession() {
        stopPrimarySession()
    }

    func stopPrimarySession() {
        restartWarmSessionAfterStop = false
        if sessionOwner == .hotkey {
            stopHotkeyWarmSession(restartAfterStop: false)
        } else {
            stopSession(reason: "ui-manual-stop", submitPending: false)
        }
    }

    var primarySessionButtonTitle: String {
        guard isRunning else {
            return "Start Listening"
        }
        if captureState == "recording" {
            return "Stop Recording"
        }
        if captureState == "warm" {
            return "Stop Warm Session"
        }
        return "Stop Listening"
    }

    /// Hotkey pressed: recording starts at once. In a hands-free turn the
    /// press finishes it instead (the text is typed only).
    func handleHotkeyPress(source: String = "hotkey") {
        cancelPushToActPanel()
        if hotkeyHandsFree {
            finishHandsFreeTurn(.typeOnly, source: source)
            return
        }
        hotkeyPressedAt = ProcessInfo.processInfo.systemUptime
        startHotkeySession(source: source)
    }

    /// Hotkey released. After a hold the turn is submitted (push-to-talk);
    /// after a tap it keeps recording hands-free.
    func handleHotkeyRelease(source: String = "hotkey") {
        guard !hotkeyHandsFree else {
            return
        }
        let pressedAt = hotkeyPressedAt
        hotkeyPressedAt = nil
        if hotkeyPressed, let pressedAt,
           HotkeyTapOrHold.isTap(heldFor: ProcessInfo.processInfo.systemUptime - pressedAt) {
            beginHandsFreeTurn(source: source)
            return
        }
        stopHotkeySession(source: source)
    }

    /// A tap: the turn goes on recording; Enter, Esc and the hotkey end it.
    private func beginHandsFreeTurn(source: String) {
        hotkeyHandsFree = true
        if liveTyper != nil {
            // The user's own keys tell what stands before the cursor where
            // the field does not (a full stop typed by hand), and whether
            // the cursor was moved during the turn. The hotkey that ends
            // the turn is not one of them.
            handsFreeKeys.ignoredShortcutKey = (try? UntypeHotkeyDescriptor(settings.hotkey))?.keyCode.map { Int64($0) }
            handsFreeKeys.onUserKeystroke = { [weak self] keystroke in
                dispatchToUI { [weak self] in
                    guard let self, self.hotkeyHandsFree else {
                        return
                    }
                    self.liveTyper?.userKeystroke(keystroke)
                }
            }
        }
        let keysCaught = handsFreeKeys.start()
        overlay?.setHandsFreeHint(keysCaught
            ? "Enter send · tap again type · Esc cancel"
            : "Tap again to finish")
        appendEvent("diagnostic.info: [untype] push-to-talk tapped: recording hands-free until Enter (type and send), \(settings.hotkey) (type only) or Esc (discard) (\(source))")
        if !keysCaught {
            appendEvent("diagnostic.warning: [untype] Enter and Esc cannot be caught (macOS did not allow the key tap); press \(settings.hotkey) to finish the turn")
        }
        if settings.handsFree.leavesPunctuationToUser, let liveTyper {
            let pause = settings.handsFree.addsPeriodAfterPause ? HandsFreePreferences.pausePeriodSeconds : nil
            liveTyper.onCaretContext = { [weak self] answer in
                self?.appendEvent("diagnostic.info: [untype] hands-free: \(answer)")
            }
            liveTyper.leavePunctuationToUser(pausePeriodSeconds: pause)
            appendEvent("diagnostic.info: [untype] hands-free: you end the sentences (no full stop at a pause\(pause == nil ? "" : " shorter than \(Int(HandsFreePreferences.pausePeriodSeconds)) s"), a capital only after one)")
        }
    }

    /// Ends a hands-free turn the way the user chose.
    func finishHandsFreeTurn(_ finish: HotkeyTurnFinish, source: String) {
        guard hotkeyHandsFree else {
            return
        }
        endHandsFree()
        appendEvent("diagnostic.info: [untype] hands-free turn finished: \(finish.rawValue) (\(source))")
        switch finish {
        case .typeOnly:
            stopHotkeySession(source: source)
        case .typeAndSend:
            sendAfterDelivery = settings.focusedInput
            stopHotkeySession(source: source)
        case .discard:
            discardHotkeySession(source: source)
        }
    }

    private func endHandsFree() {
        guard hotkeyHandsFree else {
            return
        }
        hotkeyHandsFree = false
        handsFreeKeys.onUserKeystroke = nil
        handsFreeKeys.stop()
        overlay?.setHandsFreeHint(nil)
    }

    /// Esc in a hands-free turn: nothing is submitted, and the text typed
    /// live into the field is removed.
    private func discardHotkeySession(source: String) {
        if hotkeyPressQueued {
            hotkeyPressQueued = false
            hotkeyPressed = false
            appendEvent("diagnostic.info: [untype] push-to-talk discarded before it started (\(source))")
            return
        }
        guard hotkeyPressed else {
            return
        }
        hotkeyPressed = false
        captureState = "finalizing"
        hotkeySessionControl?.close()
        if let typer = liveTyper {
            liveTyper = nil
            typer.hold()
            Task { @MainActor in
                _ = await typer.reconcile(with: "")
            }
        }
        appendEvent("diagnostic.info: [untype] push-to-talk discarded (\(source))")
        restartWarmSessionAfterStop = settings.hotkeyEnabled
        stopSession(reason: "ui-hotkey-discard", submitPending: false)
        overlay?.showNotice("Discarded", seconds: 1)
    }

    /// Push-to-Act (selection hotkey) pressed: the text selected in the app
    /// in front is read, the Push-to-Act pop-up lets the user pick the model,
    /// operators and translation direction for this run, and Enter processes
    /// the text and replaces the selection. No recording; push-to-talk state
    /// is never touched.
    func handleSelectionHotkey(source: String = "push-to-act") {
        guard settings.selectionHotkeyEnabled else {
            return
        }
        guard !selectionHotkeyInFlight else {
            appendEvent("diagnostic.info: [untype] push-to-act ignored: the previous one is still open or running")
            return
        }
        guard !hotkeyPressed, !runtimeStopInFlight, sessionOwner != .manual else {
            appendEvent("diagnostic.warning: [untype] push-to-act ignored while a dictation turn is in progress")
            return
        }
        let frontmost = NSWorkspace.shared.frontmostApplication
        guard let target = frontmost, isExternalFocusedInputApplication(target) else {
            appendEvent("diagnostic.warning: [untype] push-to-act: select text in another app first")
            overlay?.showNotice("Select text in another app first")
            return
        }
        selectionHotkeyInFlight = true
        appendEvent("diagnostic.info: [untype] push-to-act (\(source))")
        Task { @MainActor [weak self] in
            let selected: String?
            let method: String
            var anchor: SelectionAnchor?
            var wholeField: WholeFieldSelection?
            var terminalPrompt: TerminalPromptAnchor?
            switch SelectedTextReader.readAccessibility() {
            case .selected(let text):
                selected = text
                method = "accessibility"
                anchor = SelectedTextReader.captureAnchor(expectedText: text)
            case .nothingSelected:
                // Nothing selected: the whole text of the active field,
                // selected so it is replaced like a selection.
                wholeField = SelectedTextReader.selectWholeFocusedField()
                selected = wholeField?.text
                method = wholeField == nil ? "accessibility" : "accessibility, whole field"
                if let text = wholeField?.text {
                    anchor = SelectedTextReader.captureAnchor(expectedText: text)
                }
            case .unsupported:
                if let copied = await SelectedTextReader.readByCopying() {
                    selected = copied
                    method = "copy"
                } else {
                    // A terminal with nothing selected: the prompt box of a
                    // coding agent (Claude Code), read from the screen text.
                    terminalPrompt = SelectedTextReader.readTerminalPrompt()
                    selected = terminalPrompt?.text
                    method = terminalPrompt == nil ? "copy" : "terminal prompt"
                }
            }
            guard let self else {
                return
            }
            guard let selected else {
                self.appendEvent("diagnostic.warning: [untype] push-to-act: no selected text and no text in the active field (\(method))")
                self.selectionHotkeyInFlight = false
                self.overlay?.showNotice("No selected text or field text found")
                return
            }
            self.appendEvent("diagnostic.info: [untype] selected text captured (\(selected.count) characters, \(method), push-to-act, \(target.localizedName ?? "unknown app")\(anchor == nil ? "" : ", anchored"))")
            self.showPushToActPanel(selectedText: selected, anchor: anchor, wholeField: wholeField, terminalPrompt: terminalPrompt, target: target)
        }
    }

    /// Opens the Push-to-Act pop-up over the app holding the selection.
    private func showPushToActPanel(
        selectedText: String,
        anchor: SelectionAnchor?,
        wholeField: WholeFieldSelection?,
        terminalPrompt: TerminalPromptAnchor?,
        target: NSRunningApplication
    ) {
        let alternativeModel = settings.altLlmProvider.isEmpty || settings.altLlmModel.isEmpty
            ? nil
            : settings.altLlmModel
        let alternative2Model = settings.alt2LlmProvider.isEmpty || settings.alt2LlmModel.isEmpty
            ? nil
            : settings.alt2LlmModel
        let choice = PushToActChoice(
            settings: settings,
            alternativeAvailable: alternativeModel != nil,
            alternative2Available: alternative2Model != nil
        )
        let panel = pushToActPanel ?? PushToActPanelController()
        pushToActPanel = panel
        panel.show(
            choice: choice,
            selectedText: selectedText,
            wholeFieldName: wholeField != nil ? "whole field" : terminalPrompt != nil ? "terminal prompt" : nil,
            primaryModel: settings.llmModel,
            alternativeModel: alternativeModel,
            alternative2Model: alternative2Model,
            onRun: { [weak self] choice in
                self?.runPushToAct(choice: choice, selectedText: selectedText, anchor: anchor, terminalPrompt: terminalPrompt, target: target)
            },
            onCancel: { [weak self] in
                // Put back the caret the whole-field selection replaced.
                wholeField?.restore()
                self?.appendEvent("diagnostic.info: [untype] push-to-act cancelled")
                self?.selectionHotkeyInFlight = false
                if NSWorkspace.shared.frontmostApplication?.processIdentifier != target.processIdentifier {
                    target.activate(options: [.activateAllWindows])
                }
            }
        )
    }

    /// Closes an open Push-to-Act pop-up (a push-to-talk press takes over).
    private func cancelPushToActPanel() {
        guard let pushToActPanel, pushToActPanel.isVisible else {
            return
        }
        pushToActPanel.cancel()
    }

    private func runPushToAct(
        choice: PushToActChoice,
        selectedText selected: String,
        anchor: SelectionAnchor?,
        terminalPrompt: TerminalPromptAnchor?,
        target: NSRunningApplication
    ) {
        guard let operators = choice.operators else {
            selectionHotkeyInFlight = false
            return
        }
        appendEvent("diagnostic.info: [untype] push-to-act run (\(Self.pushToActModelLabel(choice.model)) LLM, translation \(choice.translationPolicy.rawValue)\(choice.screenshot ? ", screenshot" : ""))")
        rememberPushToActChoice(choice)
        overlay?.show(phase: "finalizing")
        guard choice.screenshot else {
            startPushToActRun(choice: choice, operators: operators, selectedText: selected, screenshot: nil, anchor: anchor, terminalPrompt: terminalPrompt, target: target)
            return
        }
        // The pop-up is closed; only the target's window is captured.
        Task { @MainActor [weak self] in
            guard let self else {
                return
            }
            guard let screenshot = await self.captureScreenshot(of: target) else {
                self.selectionHotkeyInFlight = false
                self.overlay?.showNotice("Screenshot failed — see the event log")
                return
            }
            self.copyScreenshotToClipboard(screenshot)
            self.startPushToActRun(choice: choice, operators: operators, selectedText: selected, screenshot: screenshot, anchor: anchor, terminalPrompt: terminalPrompt, target: target)
        }
    }

    private func startPushToActRun(
        choice: PushToActChoice,
        operators: OperatorState,
        selectedText selected: String,
        screenshot: WindowScreenshot?,
        anchor: SelectionAnchor?,
        terminalPrompt: TerminalPromptAnchor?,
        target: NSRunningApplication
    ) {
        let currentSettings = settings
        let askConversationStore = askConversation
        let modelBox = WeakUntypeUIModelBox(self)
        let translationPolicy = choice.translationPolicy
        let secondAlternative = choice.model == .alternative2
        var selectionReplacer: (@Sendable (String) async -> FocusedInputDeliveryResult?)?
        if let anchor {
            selectionReplacer = { @Sendable (text: String) async -> FocusedInputDeliveryResult? in
                let result: FocusedInputDeliveryResult? = await MainActor.run { anchor.replace(with: text) }
                if result == nil {
                    dispatchToUI { [modelBox] in
                        modelBox.model?.appendEvent("diagnostic.info: [untype] push-to-act: the selection could not be replaced in place; using focused-input delivery")
                    }
                }
                return result
            }
        }
        if let terminalPrompt {
            selectionReplacer = Self.terminalPromptReplacer(terminalPrompt, target: target, modelBox: modelBox)
        }
        let replacer = selectionReplacer
        Task.detached { [modelBox] in
            do {
                let config = try ConfigResolver(requireProtocolOutputForHybrid: false)
                    .resolve(argv: try currentSettings.sessionArguments())
                _ = try await UntypeRuntimeFactory.runSelectionHotkey(
                    config: config,
                    operators: operators,
                    translationPolicy: translationPolicy,
                    secondAlternative: secondAlternative,
                    selectedText: selected,
                    screenshot: screenshot,
                    askConversation: askConversationStore,
                    protocolOutput: UIEventTextOutput { line in
                        dispatchToUI { [modelBox] in
                            modelBox.model?.appendEvent("protocol.event: \(line.trimmingCharacters(in: .whitespacesAndNewlines))")
                        }
                    },
                    diagnostics: { line, warning in
                        let text = line.trimmingCharacters(in: .whitespacesAndNewlines)
                        dispatchToUI { [modelBox] in
                            modelBox.model?.appendEvent("\(warning ? "diagnostic.warning" : "diagnostic.info"): \(text)")
                        }
                    },
                    selectionReplacer: replacer,
                    focusedInputPreparation: {
                        await MainActor.run {
                            if NSWorkspace.shared.frontmostApplication?.processIdentifier != target.processIdentifier {
                                target.activate(options: [.activateAllWindows])
                            }
                        }
                    }
                )
            } catch {
                dispatchToUI { [modelBox] in
                    modelBox.model?.appendEvent("session.error: \(uiDiagnosticLine(error))")
                }
            }
            dispatchToUI { [modelBox] in
                modelBox.model?.finishSelectionHotkey()
            }
        }
    }

    /// Push-to-Act in a terminal prompt: deletes the prompt with one
    /// Backspace per character (the cursor is expected at its end), then
    /// checks the screen. Empty: nil, so ordinary delivery types the result.
    /// Not empty (the cursor was elsewhere): a failure, nothing is typed and
    /// the result goes to the clipboard.
    private static func terminalPromptReplacer(
        _ prompt: TerminalPromptAnchor,
        target: NSRunningApplication,
        modelBox: WeakUntypeUIModelBox
    ) -> @Sendable (String) async -> FocusedInputDeliveryResult? {
        { @Sendable (text: String) async -> FocusedInputDeliveryResult? in
            await MainActor.run {
                if NSWorkspace.shared.frontmostApplication?.processIdentifier != target.processIdentifier {
                    target.activate(options: [.activateAllWindows])
                }
            }
            try? await Task.sleep(for: .milliseconds(80))
            await SelectedTextReader.pressBackspace(times: prompt.text.count)
            for _ in 0..<15 {
                try? await Task.sleep(for: .milliseconds(100))
                if await MainActor.run(body: { prompt.currentPrompt() }) == nil {
                    dispatchToUI { [modelBox] in
                        modelBox.model?.appendEvent("diagnostic.info: [untype] push-to-act: terminal prompt cleared (\(prompt.text.count) characters)")
                    }
                    return nil
                }
            }
            try? MacOSClipboardWriter.writeToSystemPasteboard(text)
            return .failure(
                code: "terminal_prompt_not_cleared",
                message: "The terminal prompt was not empty after \(prompt.text.count) Backspaces (was the cursor at the end of the prompt?). The result was not typed; it is on the clipboard."
            )
        }
    }

    private static func pushToActModelLabel(_ model: PushToActModel) -> String {
        switch model {
        case .primary: return "primary"
        case .alternative: return "alternative"
        case .alternative2: return "second alternative"
        }
    }

    private func finishSelectionHotkey() {
        selectionHotkeyInFlight = false
        if !hotkeyPressed, !runtimeStopInFlight {
            overlay?.hideAfterDelay()
        }
    }

    func startHotkeySession(source: String = "hotkey") {
        guard settings.hotkeyEnabled else {
            appendEvent("diagnostic.warning: [untype] push-to-talk ignored because the hotkey is disabled")
            return
        }
        guard sessionOwner != .manual else {
            appendEvent("diagnostic.warning: [untype] push-to-talk ignored while a manual session is running")
            return
        }
        if runtimeStopInFlight, sessionOwner == .hotkey {
            // The previous turn is still being delivered (or the warm session
            // recycled). Its runtime and live typing must stay untouched, so
            // the new turn starts when that stop completes.
            hotkeyPressQueued = true
            hotkeyPressed = true
            clearWarmSessionRecycleTimer()
            appendEvent("diagnostic.info: [untype] push-to-talk queued until the previous turn is delivered (\(source))")
            return
        }
        hotkeyPressed = true
        sendAfterDelivery = false
        captureState = "recording"
        latestTranscript = ""
        timeline.clearPartial()
        captureFocusedInputTarget(reason: "hotkey-press")
        turnContext.begin(selectionRole: settings.selectionRoleValue)
        selectionCopyTask = nil
        sentenceAnchor = nil
        turnFieldAnchor = nil
        replacesEditedFieldText = false
        turnTextIsProcessed = false
        startLiveTyping()
        captureSelectedText()
        captureWindowScreenshot()
        captureWindowText()
        clearWarmSessionRecycleTimer()
        let control = hotkeySessionControl ?? HotkeySessionControl()
        control.waveform.configure(sampleRate: settings.sampleRate)
        control.open()
        hotkeySessionControl = control
        overlay?.show(phase: "recording")
        if runtime != nil, sessionOwner == .hotkey, sessionState == TranscriptionSessionState.stopped.rawValue {
            // The runtime ended on its own before its stop event was handled;
            // never record into it.
            appendEvent("diagnostic.warning: [untype] push-to-talk found a stopped session; starting a new one")
            runtime = nil
            sessionOwner = nil
        }
        if runtime == nil, sessionOwner == nil {
            clearWarmSessionRewarmTimer()
            startSession(owner: .hotkey, audioGate: control)
        }
        appendEvent("diagnostic.info: [untype] push-to-talk started (\(source))")
    }

    func stopHotkeySession(source: String = "hotkey") {
        if hotkeyPressQueued {
            hotkeyPressQueued = false
            hotkeyPressed = false
            appendEvent("diagnostic.warning: [untype] push-to-talk released before the previous turn was delivered; nothing was recorded (\(source))")
            return
        }
        guard hotkeyPressed else {
            return
        }
        let releaseMarker = ReleaseLatencyReleaseMarker()
        hotkeyPressed = false
        captureState = "finalizing"
        hotkeySessionControl?.close()
        appendEvent("diagnostic.info: [untype] push-to-talk stopped (\(source))")
        restartWarmSessionAfterStop = settings.hotkeyEnabled
        stopSession(reason: "ui-hotkey-release", submitPending: true, releaseMarker: releaseMarker)
        // The processing wave stays until the turn is delivered (the stop
        // completion hides it), however long the model takes.
        overlay?.show(phase: "finalizing")
    }

    func toggleOperator(_ key: OperatorKey) {
        guard settings.isAvailable(key) else {
            // An experimental operator while they are switched off.
            return
        }
        update(UntypeUISettings.operatorPatch(key, !settings.value(of: key)))
        // Switched on mid-turn: capture the window now.
        if key == .screenshot, settings.screenshot, hotkeyPressed, !turnContext.hasScreenshot {
            captureWindowScreenshot()
        }
        if key == .windowText, settings.windowText, hotkeyPressed, !turnContext.hasWindowText {
            captureWindowText()
        }
    }

    /// Settings → Operators: whether a change lasts one push-to-talk turn.
    func setOperatorPerTurn(_ key: OperatorKey, _ perTurn: Bool) {
        update(UntypeUISettingsPatch(perTurnOperators: settings.settingPerTurn(key, perTurn)))
    }

    /// After a delivered push-to-talk turn, operators set to "this turn only"
    /// switch off again (before the next session is warmed with them).
    private func resetPerTurnOperators() {
        guard let patch = settings.perTurnResetPatch() else {
            return
        }
        let names = OperatorKey.allCases.filter { settings.isPerTurn($0) && settings.value(of: $0) }.map(\.rawValue)
        appendEvent("diagnostic.info: [untype] per-turn operators switched off: \(names.joined(separator: ", "))")
        update(patch)
    }

    /// Starts a new Ask conversation (the Follow-up history is dropped).
    func startNewAskConversation() {
        askConversation.clear()
        appendEvent("diagnostic.info: [untype] new Ask conversation")
    }

    var askConversationLength: Int {
        askConversation.exchanges.count
    }

    func clearTranscriptTimeline() {
        timeline.clear()
        latestTranscript = ""
        appendEvent("transcript.cleared")
        overlay?.hideAfterDelay()
    }

    var canExportTranscript: Bool {
        transcriptExportDocument != nil
    }

    var canExportEvents: Bool {
        eventsExportDocument != nil
    }

    func copyTranscriptExport() {
        copyExport(transcriptExportDocument)
    }

    func copyTranscriptSection(
        _ text: String,
        kind: UntypeUITranscriptSectionCopyKind
    ) {
        guard let payload = UntypeUITranscriptSectionCopyPayload(kind: kind, text: text) else {
            return
        }
        do {
            try MacOSClipboardWriter.writeToSystemPasteboard(payload.text)
            appendEvent("transcript.\(payload.kind.eventName).copied")
        } catch {
            appendEvent("diagnostic.warning: \(error.localizedDescription)")
        }
    }

    func saveTranscriptExport() {
        saveExport(transcriptExportDocument)
    }

    func copyEventsExport() {
        copyExport(eventsExportDocument)
    }

    func saveEventsExport() {
        saveExport(eventsExportDocument)
    }

    func stopFromApplicationQuit() {
        clearWarmSessionRecycleTimer()
        clearWarmSessionRewarmTimer()
        appendEvent("session.state: quitting")
        eventLogFile.flush()
        if let runtime {
            Task.detached {
                await runtime.stop(reason: "ui-quit", submitPending: false)
            }
        }
    }

    private var transcriptExportDocument: UntypeUIExportDocument? {
        UntypeUIExportDocument.transcript(from: timeline)
    }

    private var eventsExportDocument: UntypeUIExportDocument? {
        UntypeUIExportDocument.events(from: events)
    }

    private func copyExport(_ document: UntypeUIExportDocument?) {
        let router = UntypeUIExportActionRouter(
            copyText: MacOSClipboardWriter.writeToSystemPasteboard,
            saveDocument: { _ in }
        )
        do {
            let copied = try router.copy(document)
            appendEvent("export.copied: \(copied.kind.displayName)")
        } catch UntypeUIExportActionError.emptyContent {
            return
        } catch {
            appendEvent("diagnostic.warning: \(error.localizedDescription)")
        }
    }

    private func saveExport(_ document: UntypeUIExportDocument?) {
        guard let document, document.hasContent else {
            return
        }
        do {
            if try writeExportDocumentWithSavePanel(document) {
                appendEvent("export.saved: \(document.kind.displayName)")
            }
        } catch {
            appendEvent("diagnostic.warning: Could not save \(document.kind.displayName): \(error.localizedDescription)")
        }
    }

    private func writeExportDocumentWithSavePanel(_ document: UntypeUIExportDocument) throws -> Bool {
        let panel = NSSavePanel()
        panel.title = "Save \(document.kind.displayName.capitalized)"
        panel.nameFieldStringValue = document.suggestedFileName
        panel.canCreateDirectories = true
        panel.allowedContentTypes = [.plainText]
        guard panel.runModal() == .OK, let url = panel.url else {
            return false
        }
        try document.text.write(to: url, atomically: true, encoding: .utf8)
        return true
    }

    private func startSession(owner: UntypeUISessionOwner, audioGate: RuntimeAudioGate? = nil) {
        guard runtime == nil, sessionOwner == nil else {
            return
        }
        if owner != .hotkey {
            // A sentence captured for a push-to-talk turn never carries over.
            sentenceAnchor = nil
            turnContext.setSentence(nil)
        }
        sessionState = "starting"
        isRunning = true
        audioStatus = "waiting"
        latestTranscript = ""
        timeline.clearPartial()
        sessionOwner = owner
        appendEvent("session.state: starting")
        let currentSettings = settings
        let turnContextStore = turnContext
        let askConversationStore = askConversation
        let modelBox = WeakUntypeUIModelBox(self)
        turnContextStore.setFieldTextReader { @MainActor in
            await modelBox.model?.editedTurnText()
        }
        let voiceFilter = wantedVoiceFilter()
        sessionVoiceFilter = voiceFilter
        let sessionWords = dictionary
        sessionDictionary = sessionWords
        if settings.voiceFilter.isOn, voiceFilter == nil {
            appendEvent(settings.provider == STTProvider.soniox.rawValue
                ? "diagnostic.warning: [untype] only my voice is on but your voice is not learned yet (Settings → Speech → Learn); all voices are transcribed"
                : "diagnostic.warning: [untype] only my voice works with Soniox only; all voices are transcribed")
        }
        sessionTask = Task.detached { [modelBox] in
            do {
                dispatchToUI { [modelBox] in
                    modelBox.model?.appendEvent("diagnostic.info: [untype] preparing UI session arguments")
                }
                let args = try currentSettings.sessionArguments()
                dispatchToUI { [modelBox] in
                    modelBox.model?.appendEvent("diagnostic.info: [untype] resolving UI session configuration")
                }
                let config = try ConfigResolver(requireProtocolOutputForHybrid: false).resolve(argv: args)
                try Task.checkCancellation()
                for warning in config.warnings {
                    dispatchToUI { [modelBox] in
                        modelBox.model?.appendEvent("diagnostic.warning: \(warning)")
                    }
                }
                try Task.checkCancellation()
                dispatchToUI { [modelBox] in
                    modelBox.model?.appendEvent("diagnostic.info: [untype] creating UI runtime")
                }
                let runtime = try UntypeRuntimeFactory.makeForUI(
                    config: config,
                    audioGate: audioGate,
                    transcript: { event in
                        dispatchToUI { [modelBox] in
                            modelBox.model?.handleTranscript(event)
                        }
                    },
                    protocolOutput: UIEventTextOutput { line in
                        dispatchToUI { [modelBox] in
                            modelBox.model?.appendEvent("protocol.event: \(line.trimmingCharacters(in: .whitespacesAndNewlines))")
                        }
                    },
                    diagnosticsOutput: UIEventTextOutput { _ in },
                    eventSink: { event in
                        dispatchToUI { [modelBox] in
                            modelBox.model?.handleSessionEvent(event, owner: owner)
                        }
                    },
                    focusedInputPreparation: {
                        let activated = await MainActor.run {
                            modelBox.model?.prepareFocusedInputDelivery() ?? false
                        }
                        try? await Task.sleep(nanoseconds: 150_000_000)
                        guard activated else {
                            return
                        }
                        // The app the dictation started in was brought back:
                        // wait until it is in front (at most a second more).
                        var inFront = false
                        for _ in 0..<20 {
                            inFront = await MainActor.run(body: { modelBox.model?.focusedInputOriginIsFrontmost ?? true })
                            if inFront {
                                break
                            }
                            try? await Task.sleep(nanoseconds: 50_000_000)
                        }
                        if !inFront {
                            dispatchToUI { [modelBox] in
                                modelBox.model?.appendEvent("diagnostic.warning: [untype] the app the dictation started in did not come to the front; the text goes to the app in front")
                            }
                        }
                        try? await Task.sleep(nanoseconds: 100_000_000)
                    },
                    focusedInputCompletion: { delivered in
                        // Let the last keystrokes land before Return is
                        // pressed or the focus moves.
                        try? await Task.sleep(nanoseconds: 150_000_000)
                        await MainActor.run {
                            modelBox.model?.finishFocusedInputDelivery(delivered: delivered)
                        }
                    },
                    focusedInputReconciliation: { @MainActor text in
                        await modelBox.model?.reconcileLiveInput(text) ?? .notLive
                    },
                    focusedInputSentenceDelivery: { @MainActor text in
                        await modelBox.model?.prepareSentenceDelivery(text) ?? .notUsed
                    },
                    streamingProgress: { accumulated in
                        // DISPLAY ONLY: progressively update the already-existing
                        // `finalizing` overlay phase as streamed LLM tokens arrive.
                        // Hops to the main actor exactly like the transcript/eventSink
                        // sinks above. Does NOT touch focused-input delivery, which stays
                        // atomic on completion of the strictly-parsed final text.
                        _ = accumulated
                        dispatchToUI { [modelBox] in
                            modelBox.model?.overlay?.show(phase: "finalizing")
                        }
                    },
                    turnContext: turnContextStore,
                    askConversation: askConversationStore,
                    voiceFilter: voiceFilter,
                    voiceFilterEvents: { event in
                        dispatchToUI { [modelBox] in
                            modelBox.model?.handleVoiceFilterEvent(event)
                        }
                    },
                    dictionary: sessionWords
                )
                dispatchToUI { [modelBox] in
                    modelBox.model?.runtime = runtime
                    modelBox.model?.appendEvent("diagnostic.info: [untype] starting UI runtime")
                }
                try await runtime.start()
                if Task.isCancelled {
                    await runtime.stop(reason: "ui-start-cancelled", submitPending: false)
                    return
                }
            } catch {
                if Task.isCancelled || error is CancellationError {
                    dispatchToUI { [modelBox] in
                        modelBox.model?.resetStoppedSessionState(reason: "ui-start-cancelled")
                    }
                    return
                }
                dispatchToUI { [modelBox] in
                    modelBox.model?.appendEvent("session.error: \(uiDiagnosticLine(error))")
                    modelBox.model?.timeline.commitError(uiDiagnosticLine(error))
                    modelBox.model?.resetStoppedSessionState(reason: "ui-startup-error")
                    if owner == .hotkey {
                        modelBox.model?.hotkeySessionStartFailed(error)
                    }
                }
            }
        }
    }

    private func stopSession(
        reason: String,
        submitPending: Bool,
        releaseMarker: ReleaseLatencyReleaseMarker? = nil
    ) {
        sessionTask?.cancel()
        guard let runtime else {
            resetStoppedSessionState(reason: reason)
            if restartWarmSessionAfterStop {
                restartWarmSessionAfterStop = false
                startHotkeyWarmSession()
            }
            return
        }
        clearWarmSessionRecycleTimer()
        sessionState = "stopping"
        runtimeStopInFlight = true
        Task.detached { [weak self] in
            if let releaseMarker, let runtime = runtime as? TranscriptionSessionRuntime {
                await runtime.stop(reason: reason, submitPending: submitPending, releaseMarker: releaseMarker)
            } else {
                await runtime.stop(reason: reason, submitPending: submitPending)
            }
            let failure = runtime.recordedFailure()
            dispatchToUI { [weak self] in
                guard let self else {
                    return
                }
                if let failure {
                    self.appendEvent("session.error: \(uiDiagnosticLine(failure))")
                    self.timeline.commitError(uiDiagnosticLine(failure))
                    if self.restartWarmSessionAfterStop {
                        self.appendEvent("diagnostic.warning: [untype] warm push-to-talk restart skipped after runtime failure")
                    }
                    self.restartWarmSessionAfterStop = false
                }
                self.runtime = nil
                self.sessionOwner = nil
                self.hotkeySessionControl = nil
                self.sessionFocusedInputApplication = nil
                self.sessionState = "idle"
                self.captureState = "idle"
                self.isRunning = false
                self.hotkeyPressed = false
                self.runtimeStopInFlight = false
                self.sendAfterDelivery = false
                if self.sessionOwner == nil, !self.hotkeyPressQueued {
                    self.endHandsFree()
                }
                if reason == "ui-hotkey-release" || reason == "ui-hotkey-discard" {
                    self.resetPerTurnOperators()
                }
                if self.hotkeyPressQueued {
                    // A press arrived while this turn was being delivered:
                    // start its turn now (cold start, like a press with no
                    // warm session) instead of re-warming an idle one.
                    self.hotkeyPressQueued = false
                    self.restartWarmSessionAfterStop = false
                    self.startHotkeySession(source: "queued-press")
                    return
                }
                self.overlay?.hideAfterDelay()
                if self.restartWarmSessionAfterStop {
                    self.restartWarmSessionAfterStop = false
                    self.startHotkeyWarmSession()
                }
            }
        }
    }

    private func resetStoppedSessionState(reason: String) {
        runtime = nil
        sessionOwner = nil
        hotkeySessionControl = nil
        sessionFocusedInputApplication = nil
        hotkeyPressed = false
        endHandsFree()
        sessionState = "idle"
        captureState = "idle"
        audioStatus = "idle"
        isRunning = false
        clearWarmSessionRecycleTimer()
        overlay?.hideNow()
        appendEvent("session.state: idle (\(reason))")
    }

    private func reconcileHotkeyWarmSession(restartExistingHotkeySession: Bool = false) {
        guard settings.hotkeyEnabled else {
            clearWarmSessionRewarmTimer()
            stopHotkeyWarmSession(restartAfterStop: false)
            return
        }
        if runtime != nil || sessionOwner != nil {
            if sessionOwner == .hotkey, restartExistingHotkeySession {
                stopHotkeyWarmSession(restartAfterStop: true)
            }
            return
        }
        startHotkeyWarmSession()
    }

    private func startHotkeyWarmSession() {
        guard settings.hotkeyEnabled, runtime == nil, sessionOwner == nil else {
            return
        }
        let control = HotkeySessionControl()
        control.close()
        hotkeySessionControl = control
        captureState = "warm"
        appendEvent("diagnostic.info: [untype] push-to-talk warmed")
        startSession(owner: .hotkey, audioGate: control)
    }

    private func stopHotkeyWarmSession(restartAfterStop: Bool) {
        hotkeyPressQueued = false
        hotkeyPressed = false
        hotkeySessionControl?.close()
        clearWarmSessionRecycleTimer()
        restartWarmSessionAfterStop = restartAfterStop
        guard sessionOwner == .hotkey else {
            if !restartAfterStop {
                hotkeySessionControl = nil
            }
            return
        }
        stopSession(reason: restartAfterStop ? "ui-hotkey-warm-restart" : "ui-hotkey-warm-stop", submitPending: false)
    }

    private func scheduleWarmSessionRecycle() {
        clearWarmSessionRecycleTimer()
        guard settings.hotkeyEnabled,
              sessionOwner == .hotkey,
              runtime != nil,
              !hotkeyPressed,
              hotkeySessionControl != nil
        else {
            return
        }
        let delay = warmSessionRecycleNanoseconds
        warmSessionRecycleTask = Task.detached { [weak self] in
            // A cancelled timer must not recycle: `try?` swallows the
            // cancellation, which used to recycle at once and stop the same
            // session a second time.
            guard (try? await Task.sleep(nanoseconds: delay)) != nil, !Task.isCancelled else {
                return
            }
            dispatchToUI { [weak self] in
                self?.recycleWarmSession()
            }
        }
    }

    private func clearWarmSessionRecycleTimer() {
        warmSessionRecycleTask?.cancel()
        warmSessionRecycleTask = nil
    }

    private func recycleWarmSession() {
        guard !warmSessionRecycleInFlight,
              settings.hotkeyEnabled,
              sessionOwner == .hotkey,
              runtime != nil,
              !hotkeyPressed,
              captureState == "warm"
        else {
            return
        }
        warmSessionRecycleInFlight = true
        warmSessionRewarmAttempts = 0
        appendEvent("diagnostic.info: [untype] recycling warm push-to-talk session")
        stopHotkeyWarmSession(restartAfterStop: true)
        warmSessionRecycleInFlight = false
    }

    /// The hotkey runtime ended on its own (e.g. Soniox closed the idle warm
    /// socket). Drop it, so the next press never records into a dead session,
    /// and warm a new one.
    private func hotkeySessionEndedUnexpectedly(reason: String) {
        guard sessionOwner == .hotkey, runtime != nil else {
            return
        }
        let failure = runtime?.recordedFailure()
        let wasRecording = hotkeyPressed
        appendEvent("diagnostic.warning: [untype] push-to-talk session ended unexpectedly (\(failure.map(uiDiagnosticLine) ?? reason))")
        let lived = warmSessionListeningSince.map { Date().timeIntervalSince($0) } ?? 0
        warmSessionRewarmAttempts = WarmSessionRecovery.attemptsAfterUnexpectedStop(
            previous: warmSessionRewarmAttempts,
            lived: lived
        )
        restartWarmSessionAfterStop = false
        resetStoppedSessionState(reason: "runtime-ended")
        if wasRecording {
            timeline.commitError("The speech provider closed the session during this turn; nothing was submitted. Press again.")
        }
        scheduleWarmSessionRewarm()
    }

    /// A hotkey session failed to start. Retry with backoff, except for
    /// configuration and authentication errors, which need the user.
    fileprivate func hotkeySessionStartFailed(_ error: Error) {
        guard WarmSessionRecovery.shouldRetryStartup(after: error) else {
            appendEvent("diagnostic.warning: [untype] push-to-talk not re-warmed: fix the configuration, then toggle the hotkey")
            return
        }
        warmSessionRewarmAttempts += 1
        scheduleWarmSessionRewarm()
    }

    private func scheduleWarmSessionRewarm() {
        clearWarmSessionRewarmTimer()
        guard settings.hotkeyEnabled else {
            return
        }
        let seconds = WarmSessionRecovery.delaySeconds(attempts: warmSessionRewarmAttempts)
        appendEvent("diagnostic.info: [untype] re-warming push-to-talk in \(seconds) s")
        warmSessionRewarmTask = Task.detached { [weak self] in
            guard (try? await Task.sleep(nanoseconds: UInt64(seconds) * 1_000_000_000)) != nil, !Task.isCancelled else {
                return
            }
            dispatchToUI { [weak self] in
                guard let self, self.settings.hotkeyEnabled, self.runtime == nil, self.sessionOwner == nil else {
                    return
                }
                self.warmSessionRewarmTask = nil
                self.startHotkeyWarmSession()
            }
        }
    }

    private func clearWarmSessionRewarmTimer() {
        warmSessionRewarmTask?.cancel()
        warmSessionRewarmTask = nil
    }

    private func applyRuntimeOperatorChanges(previous: UntypeUISettings, next: UntypeUISettings) {
        guard runtime != nil else {
            return
        }
        let changes: [(OperatorKey, Bool, Bool)] = OperatorKey.allCases.map {
            ($0, previous.value(of: $0), next.value(of: $0))
        }
        for (key, old, new) in changes where old != new {
            let currentRuntime = runtime
            Task.detached { [weak self, currentRuntime] in
                do {
                    try await currentRuntime?.toggleOperator(key)
                } catch {
                    dispatchToUI { [weak self] in
                        self?.appendEvent("diagnostic.warning: \(error.localizedDescription)")
                    }
                }
            }
        }
    }

    private func handleTranscript(_ event: UITranscriptEvent) {
        switch event {
        case .partial(let text):
            latestTranscript = text
            timeline.updatePartial(text)
            appendEvent("transcript.partial: \(text)")
            liveTyper?.partial(text)
            if dictionaryTeaching != nil {
                teachTranscript.updatePartial(text)
            }
        case .final(let text):
            latestTranscript = text
            timeline.commitFinal(text)
            appendEvent("transcript.final: \(text)")
            liveTyper?.final(text)
            if dictionaryTeaching != nil {
                teachTranscript.commitFinal(text)
            }
        case .turnBoundary:
            timeline.sealCurrentTurn()
            appendEvent("transcript.turn_boundary")
        case .processed(let text):
            latestTranscript = text
            timeline.commitProcessed(text, status: processedTranscriptStatus())
            appendEvent("transcript.processed: \(text)")
        }
    }

    private func processedTranscriptStatus() -> String {
        if settings.ask {
            return settings.translate ? "answered + translated" : "answered"
        }
        switch (settings.refine, settings.translate) {
        case (true, true):
            return "refined + translated"
        case (true, false):
            return "refined"
        case (false, true):
            return "translated"
        case (false, false):
            return "processed"
        }
    }

    private func handleSessionEvent(_ event: TranscriptionSessionEvent, owner: UntypeUISessionOwner) {
        switch event {
        case .stateChanged(let state, let reason):
            sessionState = state.rawValue
            if state == .listening {
                captureState = owner == .hotkey ? (hotkeyPressed ? "recording" : "warm") : "listening"
                if owner == .hotkey {
                    warmSessionListeningSince = Date()
                }
                if owner == .hotkey, !hotkeyPressed {
                    scheduleWarmSessionRecycle()
                }
            }
            if state == .stopped {
                captureState = "idle"
            }
            appendEvent("session.state: \(state.rawValue)\(reason.map { " (\($0))" } ?? "")")
            if state == .stopped, owner == .hotkey, WarmSessionRecovery.isRuntimeInitiatedStop(reason) {
                hotkeySessionEndedUnexpectedly(reason: reason ?? "unknown")
            }
        case .ready(let message):
            appendEvent("ready: \(message)")
        case .diagnostic(let message, let warning):
            appendEvent("\(warning ? "diagnostic.warning" : "diagnostic.info"): \(message)")
            if warning, shouldSurfaceDiagnosticInTimeline(message) {
                timeline.commitError(message)
            }
        case .audioActivity(let snapshot):
            let label = audioStatusLabel(snapshot)
            audioStatus = label
            appendAudioActivityEvent(snapshot, label: label)
        }
    }

    /// The overlay's and the dropdown's record button: starts a meeting
    /// recording, or stops the one in progress and saves its transcript.
    func toggleMeetingRecording() {
        if meetingRecorder.isRecording {
            meetingBusy = true
            overlay?.showNotice("Saving the meeting transcript…")
            Task { await meetingRecorder.stop(reason: .user) }
            return
        }
        guard !meetingBusy else {
            return
        }
        let options: MeetingRecordingOptions
        do {
            options = try meetingOptions()
        } catch {
            meetingStartFailed(error)
            return
        }
        meetingBusy = true
        recordingStartedAt = Date()
        if let me = calendarMe, let meeting = recordingCalendarMeeting
            ?? MeetingCalendar.meeting(forRecordingFrom: Date(), to: Date(), in: calendarMeetings, me: me) {
            reminderQueue.handle(meeting)
        }
        if overlay?.reminderMeetingID != nil {
            overlay?.hideNow()
        }
        // The red trace shows at once; the audio fills it as soon as the
        // capture runs.
        overlay?.setMeeting(start: Date())
        meetingRecorder.onEvent = { [weak self] line in
            self?.appendEvent(line)
        }
        meetingRecorder.onFinished = { [weak self] reason, folder in
            self?.transcriptFeed.end()
            self?.meetingFinished(reason: reason, folder: folder)
        }
        meetingRecorder.onSegment = { [weak self] segment in
            self?.transcriptFeed.add(segment)
        }
        meetingRecorder.onInProgress = { [weak self] side, text in
            self?.transcriptFeed.setInProgress(text, side: side)
        }
        // Pause / Resume in the transcription window (plan-074).
        transcriptFeed.onPauseRequest = { [weak self] side, paused in
            guard let self else {
                return
            }
            let isPaused = self.meetingRecorder.setPaused(paused, side: side)
            self.transcriptFeed.setPaused(isPaused, side: side)
            if isPaused {
                // The words in progress on that side will not be finished.
                self.transcriptFeed.setInProgress("", side: side)
            }
        }
        transcriptFeed.onAttachRequest = { [weak self] in
            self?.attachClipboardToMeeting()
        }
        transcriptFeed.onDeleteRequest = { [weak self] row in
            self?.deleteFromMeeting(row)
        }
        transcriptFeed.onCutRequest = { [weak self] in
            guard let self else {
                return
            }
            let lines = self.meetingRecorder.cutAtLastSentenceEnd()
            self.transcriptFeed.noteAttach(added: [], note: lines == 0
                ? "No sentence has ended yet: nothing to put in the transcript"
                : "Ended at the last full stop: \(lines) line\(lines == 1 ? "" : "s") added")
            self.appendEvent("diagnostic.info: [untype] meeting lines ended at the last full stop on request: \(lines)")
        }
        assistant.beforeAsk = { [weak self] in
            // What was said up to the last full stop is in the transcript
            // before the assistant reads it.
            guard let self, self.meetingRecorder.isRecording else {
                return
            }
            let lines = self.meetingRecorder.cutAtLastSentenceEnd()
            if lines > 0 {
                self.appendEvent("diagnostic.info: [untype] meeting lines ended at the last full stop for the assistant: \(lines)")
            }
        }
        transcriptFeed.onAttachFilesRequest = { [weak self] files in
            self?.attachToMeeting(MeetingClipboardContent(files: files), source: "files")
        }
        Task { [weak self] in
            guard let self else {
                return
            }
            do {
                // Before the start: the first words can come while it connects.
                transcriptFeed.begin(meetingName: "")
                actionItems.reset()
                try await meetingRecorder.start(options: options)
                transcriptFeed.setMeetingFolder(meetingRecorder.folder)
                assistant.setMeeting(folder: meetingRecorder.folder, recording: true)
                meetingBusy = false
                meetingRecording = true
                overlay?.setMeeting(start: meetingRecorder.startDate)
            } catch {
                meetingBusy = false
                transcriptFeed.end()
                overlay?.setMeeting(start: nil)
                meetingStartFailed(error)
            }
        }
    }

    /// Attaches what the clipboard holds (text, a picture, copied files) to
    /// this moment of the meeting being recorded (plan-077). From the
    /// transcription window, the overlay's tray and the dropdown.
    func attachClipboardToMeeting() {
        guard meetingRecorder.isRecording else {
            overlay?.showNotice("No meeting is being recorded")
            return
        }
        let content = MeetingClipboardContent.read()
        guard !content.isEmpty else {
            let note = "Nothing to attach: the clipboard has no text, picture or file"
            transcriptFeed.noteAttach(added: [], note: note)
            overlay?.showNotice(note)
            return
        }
        attachToMeeting(content, source: "clipboard")
    }

    /// Delete on a row of the transcription window: the line or the
    /// attachment leaves the meeting being recorded and its files.
    private func deleteFromMeeting(_ row: TranscriptionRow) {
        switch row {
        case .line(let line):
            if meetingRecorder.remove(line.segment) {
                transcriptFeed.removed(row)
                appendEvent("diagnostic.info: [untype] meeting line deleted from the transcript on request (\(line.segment.text.count) characters, at \(MeetingTranscriptFormat.timestamp(line.segment.startMs)))")
            } else {
                transcriptFeed.noteAttach(added: [], note: "The line could not be deleted: the recording has ended")
            }
        case .attachment(let shown):
            Task { [weak self] in
                guard let self else {
                    return
                }
                do {
                    if try await self.meetingRecorder.removeAttachment(id: shown.id) {
                        self.transcriptFeed.removed(row)
                        self.appendEvent("diagnostic.info: [untype] meeting attachment #\(shown.id) deleted on request")
                    } else {
                        self.transcriptFeed.noteAttach(added: [], note: "The attachment could not be deleted: the recording has ended")
                    }
                } catch {
                    self.transcriptFeed.noteAttach(added: [], note: "The attachment could not be deleted — see Events")
                    self.appendEvent("diagnostic.warning: [untype] meeting attachment could not be deleted: \(error.localizedDescription)")
                }
            }
        }
    }

    /// Saves `content` (the clipboard's, or files dropped on or chosen in
    /// the transcription window) at this moment of the meeting.
    private func attachToMeeting(_ content: MeetingClipboardContent, source: String) {
        guard meetingRecorder.isRecording else {
            overlay?.showNotice("No meeting is being recorded")
            return
        }
        Task { [weak self] in
            guard let self, let result = await self.meetingRecorder.attach(content) else {
                return
            }
            let time = result.added.first?.time ?? ""
            if !result.added.isEmpty {
                let bytes = result.added.compactMap(\.bytes).reduce(0, +)
                self.appendEvent("diagnostic.info: [untype] meeting attachment saved at \(time) (\(source)): \(result.summary); \(bytes) bytes")
            }
            for failure in result.failures {
                self.appendEvent("diagnostic.warning: [untype] meeting attachment could not be saved: \(failure)")
            }
            let note: String
            if result.added.isEmpty {
                note = "Could not attach — see Events"
            } else if result.failures.isEmpty {
                note = "Attached at \(time): \(result.summary)"
            } else {
                note = "Attached at \(time): \(result.summary) · \(result.failures.count) failed — see Events"
            }
            self.transcriptFeed.noteAttach(added: result.added, note: note)
            self.overlay?.showNotice(note)
        }
    }

    /// While the user dictates into the assistant window, loud sound from
    /// the Mac (the call) is lowered so that speech recognition hears the
    /// user; it goes back when the dictation ends (plan-078).
    private func updateOutputVolumeDuck() {
        if hotkeyPressed {
            guard assistantWindowIsKey?() ?? false else {
                return
            }
            let current = SystemOutputVolume.get()
            guard let quiet = outputVolumeDuck.begin(current: current) else {
                return
            }
            if SystemOutputVolume.set(quiet) {
                appendEvent("diagnostic.info: [untype] sound lowered while dictating to the assistant (\(Int(((current ?? 0) * 100).rounded()))% → \(Int((quiet * 100).rounded()))%)")
            } else {
                _ = outputVolumeDuck.end(current: nil)
                appendEvent("diagnostic.warning: [untype] the sound could not be lowered while dictating to the assistant: this output has no volume untype can set")
            }
        } else {
            restoreOutputVolume()
        }
    }

    /// Puts the sound back where it was (the dictation ended, or untype quits).
    func restoreOutputVolume() {
        guard outputVolumeDuck.previous != nil else {
            return
        }
        if let volume = outputVolumeDuck.end(current: SystemOutputVolume.get()) {
            SystemOutputVolume.set(volume)
            appendEvent("diagnostic.info: [untype] sound back to \(Int((volume * 100).rounded()))%")
        } else {
            appendEvent("diagnostic.info: [untype] sound left as it is: it was changed during the dictation")
        }
    }

    /// A dictation turn (hotkey held, or hands-free) is kept out of the
    /// meeting being recorded when Settings → Meetings says so.
    private func updateMeetingMicrophoneMute() {
        meetingRecorder.setMicrophoneMuted(hotkeyPressed && settings.meeting.mutesMicrophoneWhileDictating)
    }

    private func meetingOptions() throws -> MeetingRecordingOptions {
        let config = try ConfigResolver(requireProtocolOutputForHybrid: false).resolve(argv: try settings.sessionArguments())
        if settings.meeting.keepsOnlyMyVoice, voiceSample == nil {
            appendEvent("diagnostic.warning: [untype] meeting: only my voice is on but your voice is not learned yet (Settings → Speech → Learn); everything the microphone hears is transcribed")
            overlay?.showNotice("Voice not learned: the microphone's transcript is not filtered")
        }
        return try MeetingRecordingOptions(
            config: config,
            folderRoot: settings.meeting.folderURL,
            silenceMinutes: settings.meeting.silenceMinutes,
            language: try settings.meeting.transcriptLanguage,
            audio: try settings.meeting.audioSettings,
            echoCancellation: settings.meeting.removesSpeakerSound,
            voiceSample: settings.meeting.keepsOnlyMyVoice ? voiceSample : nil
        )
    }

    /// ✎ on the saved notice: listen to a description of the meeting, turn
    /// it into a short title and rename the folder and its transcript.
    func nameMeeting(_ folder: URL) {
        guard !meetingNamer.isListening else {
            return
        }
        let options: MeetingRecordingOptions
        do {
            options = try meetingOptions()
        } catch {
            appendEvent("diagnostic.warning: [untype] meeting naming could not start: \(error.localizedDescription)")
            overlay?.showNotice("Naming could not start — see Events")
            return
        }
        namingFolder = folder
        namingLLM = options.llm
        meetingNamer.onDone = { [weak self] spoken in
            self?.namingHeard(spoken)
        }
        meetingNamer.onHeard = { [weak self] text in
            self?.overlay?.setNamingHeard(text)
        }
        overlay?.showNaming()
        Task { [weak self] in
            do {
                try await self?.meetingNamer.start(options: options)
            } catch {
                self?.appendEvent("diagnostic.warning: [untype] meeting naming could not start: \(error.localizedDescription)")
                self?.overlay?.showNotice("Naming could not start — see Events")
            }
        }
    }

    func finishMeetingNaming() {
        Task { await meetingNamer.finish() }
    }

    func cancelMeetingNaming() {
        Task { await meetingNamer.cancel() }
    }

    private func namingHeard(_ spoken: String?) {
        guard let folder = namingFolder else {
            return
        }
        guard let spoken, let llm = namingLLM else {
            showSavedNotice(folder, headline: "Not renamed")
            return
        }
        overlay?.showNamingWorking(heard: spoken)
        Task { [weak self] in
            let title = await MeetingNamer.title(from: spoken, llm: llm)
            guard let self else {
                return
            }
            do {
                let renamed = try MeetingNaming.rename(folder: folder, title: title)
                lastMeetingFolder = renamed
                transcriptFeed.folderRenamed(from: folder, to: renamed)
                assistant.folderRenamed(from: folder, to: renamed)
                namingFolder = nil
                appendEvent("diagnostic.info: [untype] meeting named: \(renamed.lastPathComponent)")
                showSavedNotice(renamed, headline: "Renamed")
            } catch {
                appendEvent("diagnostic.warning: [untype] meeting could not be renamed: \(error.localizedDescription)")
                overlay?.showNotice("Could not rename the meeting — see Events")
            }
        }
    }

    /// The saved card: what happened, the meeting's name in full (its date
    /// until it has one), Open (the meeting folder in Finder) and Name / Rename.
    private func showSavedNotice(_ folder: URL, headline: String) {
        let transcript = MeetingNaming.mainTranscript(in: folder)
        let name = folder.lastPathComponent
        // The title reads with spaces on the card (the folder has `-`).
        let title = (MeetingNaming.title(of: name) ?? "").replacingOccurrences(of: "-", with: " ")
        let shown = title.isEmpty ? (MeetingNaming.friendlyDate(of: name) ?? name) : title
        overlay?.showNotice(headline, detail: shown, seconds: 12, action: {
            // The meeting folder in Finder, with the transcript selected.
            if FileManager.default.fileExists(atPath: transcript.path) {
                NSWorkspace.shared.activateFileViewerSelecting([transcript])
            } else {
                NSWorkspace.shared.open(folder)
            }
        }, renameAction: { [weak self] in
            self?.nameMeeting(folder)
        }, renameLabel: title.isEmpty ? "Name" : "Rename")
    }

    /// The finished transcript as a note in Apple Notes, when the user has
    /// switched that on (plan-076). The files are saved either way.
    private func saveToAppleNotes(_ folder: URL) {
        guard settings.meeting.savesToAppleNotes else {
            return
        }
        let file = MeetingNaming.mainTranscript(in: folder)
        guard let transcript = try? String(contentsOf: file, encoding: .utf8),
              !transcript.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            appendEvent("diagnostic.warning: [untype] meeting transcript not saved to Apple Notes: the transcript file is empty or cannot be read")
            return
        }
        let name = folder.lastPathComponent
        let title = (MeetingNaming.title(of: name) ?? "").replacingOccurrences(of: "-", with: " ")
        let date = MeetingNaming.friendlyDate(of: name) ?? name
        let html = AppleNotesHTML.body(title: title.isEmpty ? "Meeting · \(date)" : "\(title) · \(date)", transcript: transcript)
        let characters = transcript.count
        Task { [weak self] in
            do {
                try await AppleNotesWriter.createNote(html: html)
                self?.appendEvent("diagnostic.info: [untype] meeting transcript saved to Apple Notes (folder “\(AppleNotesWriter.folderName)”, \(characters) characters)")
            } catch {
                self?.appendEvent("diagnostic.warning: [untype] meeting transcript not saved to Apple Notes: \(error.localizedDescription)")
                self?.overlay?.showNotice("Not saved to Apple Notes — see Events")
            }
        }
    }

    func openMeetingsFolder() {
        let folder = lastMeetingFolder ?? settings.meeting.folderURL
        try? FileManager.default.createDirectory(at: settings.meeting.folderURL, withIntermediateDirectories: true)
        NSWorkspace.shared.open(folder)
    }

    /// The assistant window opens on the meeting being recorded; without
    /// one, on the last meeting of this session.
    func prepareAssistantMeeting() {
        if meetingRecorder.isRecording, let folder = meetingRecorder.folder {
            assistant.setMeeting(folder: folder, recording: true)
        } else if !assistant.hasMeeting, let folder = lastMeetingFolder,
                  FileManager.default.fileExists(atPath: folder.path) {
            assistant.setMeeting(folder: folder, recording: false)
        }
    }

    private func meetingStartFailed(_ error: Error) {
        recordingCalendarMeeting = nil
        recordingStartedAt = nil
        let message = error.localizedDescription
        appendEvent("diagnostic.warning: [untype] meeting recording could not start: \(message)")
        if case MeetingError.screenRecordingPermission = error {
            overlay?.showNotice("Allow Screen & System Audio Recording for untype, then try again")
        } else {
            overlay?.showNotice("Meeting recording could not start — see Events")
        }
    }

    private func meetingFinished(reason: MeetingStopReason, folder: URL?) {
        meetingBusy = false
        meetingRecording = false
        lastMeetingFolder = folder ?? lastMeetingFolder
        if let folder {
            // The recording ended: the assistant goes on answering about it.
            assistant.setMeeting(folder: folder, recording: false)
        }
        overlay?.setMeeting(start: nil)
        let headline: String
        switch reason {
        case .user:
            headline = "Meeting saved"
        case .silence(let minutes):
            headline = "Ended · \(minutes) min silence"
        case .failure:
            headline = "Stopped by an error"
        }
        let calendarMeeting = recordingCalendarMeeting
        let startedAt = recordingStartedAt
        recordingCalendarMeeting = nil
        recordingStartedAt = nil
        guard let folder, FileManager.default.fileExists(atPath: MeetingNaming.mainTranscript(in: folder).path) else {
            overlay?.showNotice(headline)
            return
        }
        guard settings.meeting.calendarCLIURL != nil, let startedAt,
              MeetingNaming.title(of: folder.lastPathComponent) == nil else {
            showSavedNotice(folder, headline: headline)
            saveToAppleNotes(folder)
            return
        }
        overlay?.showNotice("Naming it from your calendar…", seconds: 30)
        Task { [weak self] in
            await self?.nameFromCalendar(folder, startedAt: startedAt, endedAt: Date(), chosen: calendarMeeting, headline: headline)
        }
    }

    /// A recording made during a meeting of the calendar takes that
    /// meeting's name (the model refines the subject and the required
    /// participants) and starts with a header saying what it was. The user
    /// can still rename it from the saved card.
    private func nameFromCalendar(_ folder: URL, startedAt: Date, endedAt: Date, chosen: CalendarMeeting?, headline: String) async {
        if chosen == nil {
            await refreshCalendar()
        }
        guard let me = calendarMe,
              let meeting = chosen ?? MeetingCalendar.meeting(forRecordingFrom: startedAt, to: endedAt, in: calendarMeetings, me: me) else {
            showSavedNotice(folder, headline: headline)
            saveToAppleNotes(folder)
            return
        }
        let title = await calendarTitle(meeting, me: me)
        do {
            let header = MeetingCalendar.transcriptHeader(meeting, me: me)
            for file in [MeetingNaming.mainTranscript(in: folder), MeetingNaming.originalTranscript(in: folder)].compactMap({ $0 }) {
                if let text = try? String(contentsOf: file, encoding: .utf8) {
                    try (header + text).write(to: file, atomically: true, encoding: .utf8)
                }
            }
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
            encoder.dateEncodingStrategy = .iso8601
            try encoder.encode(meeting).write(to: folder.appendingPathComponent("meeting.json"))
            let renamed = try MeetingNaming.rename(folder: folder, title: title)
            lastMeetingFolder = renamed
            transcriptFeed.folderRenamed(from: folder, to: renamed)
                assistant.folderRenamed(from: folder, to: renamed)
            appendEvent("diagnostic.info: [untype] meeting named from the calendar: \(renamed.lastPathComponent)")
            showSavedNotice(renamed, headline: headline)
            saveToAppleNotes(renamed)
        } catch {
            appendEvent("diagnostic.warning: [untype] meeting could not be named from the calendar: \(error.localizedDescription)")
            showSavedNotice(folder, headline: headline)
            saveToAppleNotes(folder)
        }
    }

    private func calendarTitle(_ meeting: CalendarMeeting, me: String) async -> String {
        let plain = MeetingCalendar.plainTitle(meeting, me: me)
        guard let llm = try? meetingOptions().llm,
              let model = try? LLMRefinerFactory.makeTranslator(config: llm, systemPrompt: MeetingCalendar.titlePrompt) else {
            return plain
        }
        defer { model.dispose() }
        guard let answer = try? await model.refine(MeetingCalendar.titleRequest(meeting, me: me)) else {
            appendEvent("diagnostic.warning: [untype] the calendar title model did not answer; using the calendar subject")
            return plain
        }
        let title = MeetingNaming.sanitize(answer.split(separator: "\n").first.map(String.init) ?? answer)
        return title.isEmpty ? plain : title
    }

    // MARK: Outlook calendar (reminders and names)

    /// Starts (or stops, when the calendar is off) reading the calendar and
    /// checking for meetings that start.
    func startCalendarWatch() {
        calendarTimer?.invalidate()
        calendarTimer = nil
        calendarMeetings = []
        calendarMe = nil
        calendarRefreshedAt = nil
        guard settings.meeting.calendarCLIURL != nil else {
            calendarStatus = ""
            if overlay?.reminderMeetingID != nil {
                overlay?.hideNow()
            }
            return
        }
        calendarStatus = "Reading the calendar…"
        let timer = Timer(timeInterval: 15, repeats: true) { _ in
            dispatchToUI { [weak self] in
                self?.calendarTick()
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        calendarTimer = timer
        calendarTick()
    }

    private func calendarTick() {
        let now = Date()
        let stale = calendarRefreshedAt.map {
            now.timeIntervalSince($0) >= Self.calendarRefreshInterval || !Calendar.current.isDate($0, inSameDayAs: now)
        } ?? true
        if stale, !calendarRefreshing {
            Task { [weak self] in
                await self?.refreshCalendar()
                self?.checkReminder()
            }
        }
        checkReminder()
    }

    func refreshCalendar() async {
        guard let url = settings.meeting.calendarCLIURL, !calendarRefreshing else {
            return
        }
        calendarRefreshing = true
        defer {
            calendarRefreshing = false
            calendarRefreshedAt = Date()
        }
        let cli = OutlookCalendarCLI(executable: url)
        do {
            if calendarMe == nil {
                calendarMe = try await cli.signedInAddress()
            }
            let meetings = try await cli.meetings(on: Date())
            guard settings.meeting.calendarCLIURL == url else {
                return
            }
            calendarMeetings = meetings
            calendarStatus = calendarSummary(meetings)
        } catch {
            let message = error.localizedDescription
            if calendarStatus != message {
                appendEvent("diagnostic.warning: [untype] calendar: \(message)")
            }
            calendarStatus = message
        }
    }

    private func calendarSummary(_ meetings: [CalendarMeeting]) -> String {
        guard let me = calendarMe else {
            return ""
        }
        let attended = meetings.filter { MeetingCalendar.isAttended($0, me: me) }
        let format = DateFormatter()
        format.dateFormat = "HH:mm"
        let next = attended.filter { $0.end > Date() }.min { $0.start < $1.start }
        let count = attended.count == 1 ? "1 meeting today" : "\(attended.count) meetings today"
        guard let next else {
            return count
        }
        return "\(count) · next: \(MeetingCalendar.cleanSubject(next.subject)) at \(format.string(from: next.start))"
    }

    /// Shows the "starting now" card when a meeting starts (waiting while
    /// a dictation or another card is on screen), and takes it away when
    /// it is no longer due.
    private func checkReminder() {
        guard let overlay, let me = calendarMe else {
            return
        }
        let due = reminderQueue.current(
            now: Date(),
            meetings: calendarMeetings,
            me: me,
            recording: meetingRecorder.isRecording || meetingBusy
        )
        if let due {
            let caption = MeetingCalendar.reminderCaption(due, now: Date())
            if overlay.reminderMeetingID == due.id {
                overlay.updateReminderCaption(caption)
            } else if overlay.overlayPhase == "idle", !hotkeyPressed {
                overlay.showReminder(
                    id: due.id,
                    caption: caption,
                    title: MeetingCalendar.cleanSubject(due.subject),
                    detail: MeetingCalendar.reminderDetail(due, me: me)
                )
                appendEvent("diagnostic.info: [untype] meeting reminder: \(due.subject)")
            }
        } else if overlay.reminderMeetingID != nil {
            overlay.hideNow()
        }
    }

    /// Record on the reminder: the recording is that meeting.
    func recordRemindedMeeting() {
        guard let id = overlay?.reminderMeetingID, let meeting = calendarMeetings.first(where: { $0.id == id }) else {
            overlay?.hideNow()
            return
        }
        reminderQueue.handle(meeting)
        appendEvent("diagnostic.info: [untype] meeting reminder: Record (\(meeting.subject))")
        overlay?.hideNow()
        guard !meetingRecorder.isRecording, !meetingBusy else {
            return
        }
        recordingCalendarMeeting = meeting
        toggleMeetingRecording()
    }

    func dismissReminder() {
        if let id = overlay?.reminderMeetingID, let meeting = calendarMeetings.first(where: { $0.id == id }) {
            reminderQueue.handle(meeting)
            appendEvent("diagnostic.info: [untype] meeting reminder: dismissed (\(meeting.subject))")
        }
        overlay?.hideNow()
    }

    /// Settings → Meeting recording → "Use my Outlook calendar". Turning it
    /// on finds the `nbg-m365` CLI of the Claude Code plugin.
    func setCalendarEnabled(_ enabled: Bool) {
        var meeting = settings.meeting
        if enabled {
            guard let cli = OutlookCalendarCLI.discover() else {
                calendarStatus = "The nbg-m365 CLI was not found: install the nbg-m365 Claude Code plugin and sign in."
                appendEvent("diagnostic.warning: [untype] calendar: \(calendarStatus)")
                return
            }
            meeting.calendarCLI = cli.path
        } else {
            meeting.calendarCLI = nil
        }
        setMeetingPreferences(meeting)
        startCalendarWatch()
    }

    fileprivate func appendEvent(_ line: String) {
        guard events.last != line else {
            return
        }
        eventLogFile.append(line)
        events.append(line)
        if events.count > 300 {
            events.removeFirst(events.count - 300)
        }
    }

    private func shouldSurfaceDiagnosticInTimeline(_ message: String) -> Bool {
        let normalized = message.lowercased()
        return normalized.contains("push-to-talk release")
            || normalized.contains("failed to submit pending utterance")
            || normalized.contains("operator failed")
            || normalized.contains("refine operator is enabled")
            || normalized.contains("translate operator is enabled")
            || normalized.contains("ask operator is enabled")
            || normalized.contains("ask operator failed")
            || normalized.contains("input operator failed")
    }

    private func isProtocolSwitchOnlyChange(previous: UntypeUISettings, next: UntypeUISettings) -> Bool {
        previous.provider == next.provider &&
            previous.model == next.model &&
            previous.languages == next.languages &&
            previous.sampleRate == next.sampleRate &&
            previous.endpointDetection == next.endpointDetection &&
            previous.quickClose == next.quickClose &&
            previous.protocolMode == next.protocolMode &&
            previous.translationPolicy == next.translationPolicy &&
            previous.llmEnabled == next.llmEnabled &&
            previous.llmProvider == next.llmProvider &&
            previous.llmModel == next.llmModel &&
            previous.voiceCommands == next.voiceCommands &&
            previous.altLlmProvider == next.altLlmProvider &&
            previous.altLlmModel == next.altLlmModel &&
            previous.alt2LlmProvider == next.alt2LlmProvider &&
            previous.alt2LlmModel == next.alt2LlmModel &&
            previous.hotkeyEnabled == next.hotkeyEnabled &&
            previous.hotkey == next.hotkey
    }

    private func audioStatusLabel(_ snapshot: AudioActivitySnapshot) -> String {
        UntypeUIAudioStatusFormatter.label(for: snapshot)
    }

    private func appendAudioActivityEvent(_ snapshot: AudioActivitySnapshot, label: String) {
        let category = audioActivityCategory(snapshot)
        let now = Date()
        guard category != lastAudioEventCategory || now.timeIntervalSince(lastAudioEventLoggedAt) >= audioEventInterval else {
            return
        }
        lastAudioEventCategory = category
        lastAudioEventLoggedAt = now
        let route = snapshot.mutedByGate ? "provider receives silence" : "provider receives microphone audio"
        appendEvent("audio.input: \(label); mic bytes \(snapshot.byteCount); \(route)")
    }

    private func audioActivityCategory(_ snapshot: AudioActivitySnapshot) -> String {
        if snapshot.mutedByGate {
            return "muted"
        }
        if snapshot.peak <= 0.01 {
            return "silent"
        }
        return "active"
    }
}

private final class UIEventTextOutput: TextOutput {
    private let writeLine: @Sendable (_ text: String) -> Void

    init(writeLine: @escaping @Sendable (_ text: String) -> Void) {
        self.writeLine = writeLine
    }

    func write(_ text: String) {
        writeLine(text)
    }
}

private final class WeakUntypeUIModelBox: @unchecked Sendable {
    weak var model: UntypeUIModel?

    init(_ model: UntypeUIModel?) {
        self.model = model
    }
}

@MainActor
private struct UntypeRootView: View {
    @ObservedObject var model: UntypeUIModel
    @State private var showOnboarding: Bool = false
    private static let titlebarControlHeight: CGFloat = 54
    private static let transcriptOperatorLabelMinimumContentWidth: CGFloat = 760

    var body: some View {
        Group {
            if model.settings.compactWindow {
                UntypeMiniView(model: model)
                    .toolbar { compactToolbarContent }
            } else {
                NavigationSplitView(columnVisibility: monitorSidebarVisibility) {
                    sidebarPane
                        .navigationSplitViewColumnWidth(min: 200, ideal: 220, max: 260)
                } detail: {
                    contentPane
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
                .navigationSplitViewStyle(.balanced)
                .frame(minWidth: 860, minHeight: 620)
                .toolbar { toolbarBrandContent }
                .overlay(alignment: .topTrailing) {
                    titlebarControls
                        .padding(.top, 8)
                        .padding(.trailing, 18)
                        .ignoresSafeArea(.container, edges: .top)
                }
            }
        }
        .animation(.easeInOut(duration: 0.16), value: model.settings.monitorSidebarExpanded)
        .animation(.easeInOut(duration: 0.18), value: model.settings.compactWindow)
        .preferredColorScheme(preferredColorScheme)
        .onAppear(perform: evaluateOnboarding)
        .onChange(of: model.settings.apiKeyStatus) { _, _ in evaluateOnboarding() }
        .onChange(of: model.settings.microphoneStatus) { _, _ in evaluateOnboarding() }
        .onChange(of: model.settings.accessibilityStatus) { _, _ in evaluateOnboarding() }
        .sheet(isPresented: $showOnboarding) {
            UntypeOnboardingView(model: model) {
                showOnboarding = false
            }
        }
    }

    private var preferredColorScheme: ColorScheme? {
        switch model.settings.appearance {
        case "light": return .light
        case "dark": return .dark
        default: return nil
        }
    }

    private func evaluateOnboarding() {
        if model.settings.compactWindow {
            showOnboarding = false
            return
        }
        if UntypeOnboardingView.recentlySkipped() {
            return
        }
        let micOK = UntypeStatusToneMap.microphone(model.settings.microphoneStatus) == .ok
        let axOK = UntypeStatusToneMap.accessibility(model.settings.accessibilityStatus) == .ok
        let credOK = UntypeStatusToneMap.credential(model.settings.apiKeyStatus) == .ok
        if !(micOK && axOK && credOK) {
            showOnboarding = true
        }
    }

    private func presentPermissionSetup() {
        model.refreshCredentials()
        showOnboarding = true
    }

    /// Opens the Settings window (settings and prompts).
    private var settingsButton: some View {
        Button {
            model.showSettingsWindow?(nil)
        } label: {
            Image(systemName: "gearshape")
        }
        .help("Settings and prompts (⌘,)")
    }

    @ToolbarContentBuilder
    private var compactToolbarContent: some ToolbarContent {
        ToolbarItem(placement: .primaryAction) {
            settingsButton
        }
        ToolbarItem(placement: .primaryAction) {
            Button {
                model.updateLayout(compactWindow: false)
            } label: {
                Image(systemName: "rectangle.expand.vertical")
            }
            .help("Exit Compact Mode")
            .keyboardShortcut("m", modifiers: [.command, .option])
        }
    }

    // MARK: Titlebar Controls

    @ToolbarContentBuilder
    private var toolbarBrandContent: some ToolbarContent {
        ToolbarItem(placement: .navigation) {
            Button {
                model.updateLayout(monitorSidebarExpanded: !model.settings.monitorSidebarExpanded)
            } label: {
                HStack(spacing: 6) {
                    UntypeBrandMark(size: 20)
                    Text("untype")
                        .font(.system(size: 13, weight: .semibold))
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help(model.settings.monitorSidebarExpanded ? "Hide Monitor Sidebar" : "Show Monitor Sidebar")
        }
    }

    private var monitorSidebarVisibility: Binding<NavigationSplitViewVisibility> {
        Binding(
            get: { model.settings.monitorSidebarExpanded ? .all : .detailOnly },
            set: { visibility in
                let expanded = visibility != .detailOnly
                if expanded != model.settings.monitorSidebarExpanded {
                    model.updateLayout(monitorSidebarExpanded: expanded)
                }
            }
        )
    }

    private var titlebarControls: some View {
        HStack(spacing: 10) {
            UntypeRecordButton(
                isRecording: model.isRunning,
                titleIdle: model.primarySessionButtonTitle,
                titleRecording: model.primarySessionButtonTitle
            ) {
                model.isRunning ? model.stopPrimarySession() : model.startManualSession()
            }
            .keyboardShortcut("r", modifiers: [.command])

            Button {
                model.refreshCredentials()
            } label: {
                Image(systemName: "arrow.clockwise")
            }
            .help("Refresh credentials and permission status")

            Button {
                presentPermissionSetup()
            } label: {
                Image(systemName: "lock.shield")
            }
            .help("Open permission setup")
            .keyboardShortcut("p", modifiers: [.command, .option])

            Menu {
                Picker("Appearance", selection: appearanceBinding) {
                    Label("System", systemImage: "circle.lefthalf.filled").tag("system")
                    Label("Light", systemImage: "sun.max").tag("light")
                    Label("Dark", systemImage: "moon.fill").tag("dark")
                }
                .pickerStyle(.inline)
            } label: {
                Image(systemName: appearanceIcon)
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize()
            .help("Appearance: \(model.settings.appearance.capitalized)")

            settingsButton

            Button {
                model.updateLayout(compactWindow: true)
            } label: {
                Image(systemName: "rectangle.compress.vertical")
            }
            .help("Enter Compact Mode")
            .keyboardShortcut("m", modifiers: [.command, .option])
        }
        .controlSize(.small)
        .padding(.horizontal, 10)
        .padding(.vertical, 7)
        .background(.thinMaterial, in: Capsule(style: .continuous))
        .overlay(
            Capsule(style: .continuous)
                .strokeBorder(Color.primary.opacity(0.08))
        )
    }

    private var appearanceBinding: Binding<String> {
        Binding(
            get: { model.settings.appearance },
            set: { model.updateLayout(appearance: $0) }
        )
    }

    private var appearanceIcon: String {
        switch model.settings.appearance {
        case "light": return "sun.max"
        case "dark": return "moon.fill"
        default: return "circle.lefthalf.filled"
        }
    }

    private var statusStrip: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                HStack(spacing: 6) {
                    Text(model.settings.provider)
                        .font(.system(size: 11, weight: .semibold, design: .monospaced))
                        .foregroundStyle(UntypeDesignTokens.accentAmber)
                    Text("·")
                        .foregroundStyle(.secondary)
                    Text(model.settings.protocolMode)
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundStyle(.secondary)
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 5)
                .background(.thinMaterial, in: Capsule(style: .continuous))
                .overlay(
                    Capsule(style: .continuous)
                        .strokeBorder(Color.primary.opacity(0.06))
                )

                UntypeStatusPill(
                    symbol: model.isRunning ? "record.circle.fill" : "circle",
                    label: "Session",
                    value: model.sessionState,
                    tone: UntypeStatusToneMap.session(isRunning: model.isRunning, isHotkeyPressed: model.hotkeyPressed)
                )
                UntypeStatusPill(
                    symbol: "waveform",
                    label: "Audio",
                    value: model.audioStatus,
                    tone: UntypeStatusToneMap.audio(model.audioStatus)
                )
                UntypeStatusPill(
                    symbol: outputSymbol,
                    label: "Output",
                    value: outputLabel,
                    tone: outputTone
                )
                UntypeStatusPill(
                    symbol: "lock.shield",
                    label: "Permissions",
                    value: permissionLabel,
                    tone: permissionTone
                )
            }
            .padding(.vertical, 2)
        }
    }

    private var outputSymbol: String {
        switch (model.settings.clipboard, model.settings.focusedInput) {
        case (true, true): return "doc.on.clipboard"
        case (true, false): return "doc.on.doc"
        case (false, true): return "keyboard"
        default: return "circle.slash"
        }
    }

    private var outputLabel: String {
        switch (model.settings.clipboard, model.settings.focusedInput) {
        case (true, true): return "clipboard + input"
        case (true, false): return "clipboard"
        case (false, true): return "focused input"
        default: return "off"
        }
    }

    private var outputTone: UntypeStatusTone {
        (model.settings.clipboard || model.settings.focusedInput) ? .accent : .off
    }

    private var permissionLabel: String {
        let micOK = model.settings.microphoneStatus.lowercased().contains("grant") || model.settings.microphoneStatus.lowercased().contains("ok") || model.settings.microphoneStatus.lowercased().contains("authorized")
        let axOK = model.settings.accessibilityStatus.lowercased().contains("trust") || model.settings.accessibilityStatus.lowercased().contains("grant") || model.settings.accessibilityStatus.lowercased().contains("ok")
        if !micOK { return "needs mic" }
        if !axOK { return "needs ax" }
        return "ok"
    }

    private var permissionTone: UntypeStatusTone {
        permissionLabel == "ok" ? .ok : .warn
    }

    // MARK: Sidebar

    private var sidebarPane: some View {
        VStack(alignment: .leading, spacing: 12) {
            UntypeSectionHeader("Monitor")
                .padding(.horizontal, 12)
                .padding(.top, 6)
            sidebarRow("Transcript", systemImage: "text.alignleft", tag: "transcript", liveTone: model.isRunning ? .recording : nil)
            sidebarRow("History", systemImage: "clock.arrow.circlepath", tag: "history")
            sidebarRow("Events", systemImage: "list.bullet.indent", tag: "events")

            UntypeSectionHeader("Status")
                .padding(.horizontal, 12)
                .padding(.top, 8)

            VStack(alignment: .leading, spacing: 6) {
                statusLine("Microphone", value: model.settings.microphoneStatus, tone: UntypeStatusToneMap.microphone(model.settings.microphoneStatus))
                statusLine(UntypeSettingsDeepLink.accessibilityPaneName, value: model.settings.accessibilityStatus, tone: UntypeStatusToneMap.accessibility(model.settings.accessibilityStatus))
                statusLine(model.settings.apiKeyName, value: model.settings.apiKeyStatus, tone: UntypeStatusToneMap.credential(model.settings.apiKeyStatus))
                statusLine("Hotkey", value: model.settings.hotkeyEnabled ? model.settings.hotkey : "disabled", tone: model.settings.hotkeyEnabled ? .accent : .off)
            }
            .padding(10)
            .background(.thinMaterial, in: RoundedRectangle(cornerRadius: UntypeDesignTokens.cornerMedium, style: .continuous))
            .padding(.horizontal, 8)

            Spacer()
        }
        .padding(.vertical, 8)
    }

    private func sidebarRow(_ title: String, systemImage: String, tag: String, liveTone: UntypeStatusTone? = nil) -> some View {
        Button {
            model.updateLayout(selectedMonitorTab: tag)
        } label: {
            HStack(spacing: 10) {
                Image(systemName: systemImage)
                    .frame(width: 18)
                    .foregroundStyle(model.settings.selectedMonitorTab == tag ? UntypeDesignTokens.accentAmber : Color.secondary)
                Text(title)
                    .font(.system(size: 13, weight: model.settings.selectedMonitorTab == tag ? .semibold : .medium))
                    .foregroundStyle(model.settings.selectedMonitorTab == tag ? Color.primary : Color.secondary)
                Spacer()
                if let liveTone, tag == "transcript" {
                    Text("LIVE")
                        .font(.system(size: 9, weight: .bold, design: .monospaced))
                        .foregroundStyle(liveTone.color)
                        .padding(.horizontal, 5)
                        .padding(.vertical, 1)
                        .background(liveTone.color.opacity(0.18), in: RoundedRectangle(cornerRadius: 4, style: .continuous))
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .background(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(model.settings.selectedMonitorTab == tag ? UntypeDesignTokens.accentAmber.opacity(0.14) : Color.clear)
            )
        }
        .buttonStyle(.plain)
        .padding(.horizontal, 8)
    }

    private func statusLine(_ key: String, value: String, tone: UntypeStatusTone) -> some View {
        HStack(spacing: 6) {
            UntypeStatusDot(tone: tone, size: 6)
            Text(key)
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
            Spacer(minLength: 6)
            Text(value)
                .font(.system(size: 10.5, design: .monospaced))
                .foregroundStyle(tone == .warn ? UntypeDesignTokens.warnGold : Color.primary)
                .lineLimit(1)
                .truncationMode(.middle)
        }
    }

    // MARK: Content

    private var contentPane: some View {
        VStack(alignment: .leading, spacing: 12) {
            statusStrip
            switch model.settings.selectedMonitorTab {
            case "history":
                historyPane
            case "events":
                eventsPane
            default:
                transcriptPane
            }
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 14)
    }

    private var transcriptPane: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .center, spacing: 12) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Transcript")
                        .font(.system(size: 15, weight: .semibold))
                    Text(model.timeline.visibleItemCount == 0 ? "No transcript yet" : "\(model.timeline.visibleItemCount) transcript items")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                HStack(spacing: 8) {
                    UntypeWaveformView(isActive: model.isRunning, barCount: 24, height: 22)
                    Text(audioLevelLabel)
                        .font(.system(size: 11, weight: .semibold, design: .monospaced))
                        .foregroundStyle(model.isRunning ? UntypeDesignTokens.recordingRed : .secondary)
                }
                .padding(.vertical, 4)
                .padding(.horizontal, 8)
                .background(.thinMaterial, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
            }

            GeometryReader { geometry in
                transcriptActionRow(
                    showsOperatorLabels: geometry.size.width >= Self.transcriptOperatorLabelMinimumContentWidth
                )
            }
            .frame(height: 34)

            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 10) {
                        ForEach(model.timeline.turns) { turn in
                            timelineTurnView(turn)
                                .id(turn.id)
                        }
                        if let partial = model.timeline.partial {
                            livePartialView(partial)
                                .id(partial.id)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(10)
                }
                .onChange(of: model.timeline.visibleItemCount) { _, _ in
                    if let partial = model.timeline.partial {
                        proxy.scrollTo(partial.id, anchor: .bottom)
                    } else if let last = model.timeline.turns.last {
                        proxy.scrollTo(last.id, anchor: .bottom)
                    }
                }
            }
            .frame(minHeight: 180)
            .background(Color(nsColor: .textBackgroundColor))
            .clipShape(RoundedRectangle(cornerRadius: 6))
        }
    }

    private func transcriptActionRow(showsOperatorLabels: Bool) -> some View {
        HStack(spacing: 8) {
            UntypeOperatorChip(
                letter: "R",
                label: "Refine",
                isOn: model.settings.refine,
                isRecording: model.isRunning,
                showsLabel: showsOperatorLabels
            ) {
                model.toggleOperator(.refine)
            }
            UntypeOperatorChip(
                letter: "T",
                label: "Translate",
                isOn: model.settings.translate,
                isRecording: model.isRunning,
                showsLabel: showsOperatorLabels
            ) {
                model.toggleOperator(.translate)
            }
            UntypeOperatorChip(
                letter: "A",
                label: "Ask",
                isOn: model.settings.ask,
                isRecording: model.isRunning,
                showsLabel: showsOperatorLabels
            ) {
                model.toggleOperator(.ask)
            }
            if model.settings.experimentalOperators {
                UntypeOperatorChip(
                    letter: "F",
                    label: "Follow-up",
                    isOn: model.settings.followup,
                    isRecording: model.isRunning,
                    showsLabel: showsOperatorLabels
                ) {
                    model.toggleOperator(.followup)
                }
            }
            if model.settings.experimentalOperators {
                UntypeOperatorChip(
                    letter: "S",
                    label: "Selection",
                    isOn: model.settings.selection,
                    isRecording: model.isRunning,
                    showsLabel: showsOperatorLabels
                ) {
                    model.toggleOperator(.selection)
                }
            }
            UntypeOperatorChip(
                letter: "L",
                label: "Alt LLM",
                isOn: model.settings.alternative,
                isRecording: model.isRunning,
                showsLabel: showsOperatorLabels
            ) {
                model.toggleOperator(.alternative)
            }
            if model.settings.experimentalOperators {
                UntypeOperatorChip(
                    letter: "W",
                    label: "Screenshot",
                    isOn: model.settings.screenshot,
                    isRecording: model.isRunning,
                    showsLabel: showsOperatorLabels
                ) {
                    model.toggleOperator(.screenshot)
                }
            }
            if model.settings.experimentalOperators {
                UntypeOperatorChip(
                    letter: "X",
                    label: "Window text",
                    isOn: model.settings.windowText,
                    isRecording: model.isRunning,
                    showsLabel: showsOperatorLabels
                ) {
                    model.toggleOperator(.windowText)
                }
            }
            UntypeOperatorChip(
                letter: "C",
                label: "Clipboard",
                isOn: model.settings.clipboard,
                isRecording: model.isRunning,
                showsLabel: showsOperatorLabels
            ) {
                model.toggleOperator(.clipboard)
            }
            UntypeOperatorChip(
                letter: "I",
                label: "Input",
                isOn: model.settings.focusedInput,
                isRecording: model.isRunning,
                showsLabel: showsOperatorLabels
            ) {
                model.toggleOperator(.input)
            }
            Spacer()
            Button {
                model.copyTranscriptExport()
            } label: {
                Label("Copy", systemImage: "doc.on.doc")
            }
            .disabled(!model.canExportTranscript)
            Button {
                model.saveTranscriptExport()
            } label: {
                Label("Save", systemImage: "square.and.arrow.down")
            }
            .disabled(!model.canExportTranscript)
            Button {
                model.clearTranscriptTimeline()
            } label: {
                Label("Clear", systemImage: "trash")
            }
            .disabled(model.timeline.visibleItemCount == 0)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var eventsPane: some View {
        let filter = model.settings.selectedEventsFilter
        let filtered = filteredEvents(model.events, filter: filter)
        return VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .center) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Events")
                        .font(.system(size: 15, weight: .semibold))
                    Text(model.events.isEmpty
                        ? "No events yet"
                        : "\(filtered.count) of \(model.events.count) shown")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Button {
                    model.copyEventsExport()
                } label: {
                    Label("Copy", systemImage: "doc.on.doc")
                }
                .disabled(!model.canExportEvents)
                Button {
                    model.saveEventsExport()
                } label: {
                    Label("Save", systemImage: "square.and.arrow.down")
                }
                .disabled(!model.canExportEvents)
            }

            HStack(spacing: 6) {
                ForEach(Self.eventsFilterChoices, id: \.value) { choice in
                    eventsFilterChip(label: choice.label, value: choice.value)
                }
            }

            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 4) {
                        if filtered.isEmpty {
                            Text(model.events.isEmpty ? "No events yet." : "No events match the \(filter) filter.")
                                .font(.callout)
                                .foregroundStyle(.secondary)
                                .frame(maxWidth: .infinity, minHeight: 120, alignment: .center)
                        } else {
                            ForEach(Array(filtered.enumerated()), id: \.offset) { index, line in
                                Text(line)
                                    .font(.system(size: 11.5, design: .monospaced))
                                    .foregroundStyle(eventLineColor(line))
                                    .textSelection(.enabled)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .id(index)
                            }
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(10)
                }
                .onChange(of: filtered.count) { _, count in
                    if count > 0 {
                        proxy.scrollTo(count - 1, anchor: .bottom)
                    }
                }
            }
            .background(.thinMaterial, in: RoundedRectangle(cornerRadius: UntypeDesignTokens.cornerMedium, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: UntypeDesignTokens.cornerMedium, style: .continuous)
                    .strokeBorder(Color.primary.opacity(0.06))
            )
        }
    }

    private static let eventsFilterChoices: [(label: String, value: String)] = [
        ("All", "all"),
        ("Warnings", "warnings"),
        ("Provider", "provider"),
        ("Audio", "audio"),
        ("Hotkey", "hotkey"),
        ("Protocol", "protocol")
    ]

    private func eventsFilterChip(label: String, value: String) -> some View {
        let isOn = model.settings.selectedEventsFilter == value
        return Button {
            model.updateLayout(selectedEventsFilter: value)
        } label: {
            Text(label)
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(isOn ? Color.primary : Color.secondary)
                .padding(.horizontal, 10)
                .padding(.vertical, 4)
                .background(
                    Capsule(style: .continuous)
                        .fill(isOn ? UntypeDesignTokens.accentAmber.opacity(0.18) : Color.primary.opacity(0.05))
                )
                .overlay(
                    Capsule(style: .continuous)
                        .strokeBorder(isOn ? UntypeDesignTokens.accentAmber.opacity(0.45) : Color.primary.opacity(0.10))
                )
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Filter events by \(label)")
    }

    private func filteredEvents(_ events: [String], filter: String) -> [String] {
        switch filter {
        case "warnings":
            return events.filter { $0.localizedCaseInsensitiveContains("warning") || $0.localizedCaseInsensitiveContains("error") }
        case "provider":
            return events.filter {
                let lower = $0.lowercased()
                return lower.contains("soniox") || lower.contains("elevenlabs") || lower.contains("google") || lower.contains("llm") || lower.contains("provider") || lower.contains("stt")
            }
        case "audio":
            return events.filter { $0.localizedCaseInsensitiveContains("audio") || $0.localizedCaseInsensitiveContains("capture") || $0.localizedCaseInsensitiveContains("mic") }
        case "hotkey":
            return events.filter { $0.localizedCaseInsensitiveContains("hotkey") || $0.localizedCaseInsensitiveContains("ptt") || $0.localizedCaseInsensitiveContains("push") }
        case "protocol":
            return events.filter { $0.localizedCaseInsensitiveContains("protocol") || $0.localizedCaseInsensitiveContains("operator") || $0.localizedCaseInsensitiveContains("section") }
        default:
            return events
        }
    }

    private func eventLineColor(_ line: String) -> Color {
        let lower = line.lowercased()
        if lower.contains("error") { return UntypeDesignTokens.recordingRed }
        if lower.contains("warning") { return UntypeDesignTokens.warnGold }
        return .primary
    }

    private var historyPane: some View {
        let history = model.timeline.conversationHistory
        return VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .center) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("History")
                        .font(.system(size: 15, weight: .semibold))
                    Text(history.isEmpty ? "No conversation history yet" : "\(history.count) retained conversations")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Button {
                    model.clearTranscriptTimeline()
                } label: {
                    Label("Clear", systemImage: "trash")
                }
                .disabled(model.timeline.visibleItemCount == 0)
            }
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 14) {
                        if history.isEmpty {
                            Text("No conversations recorded in this session.")
                                .font(.callout)
                                .foregroundStyle(.secondary)
                                .frame(maxWidth: .infinity, minHeight: 140, alignment: .center)
                        } else {
                            ForEach(history) { turn in
                                conversationHistoryTurnView(turn)
                                    .id(turn.id)
                            }
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(12)
                }
                .onChange(of: model.timeline.conversationHistoryItemCount) { _, _ in
                    if let last = model.timeline.conversationHistory.last {
                        proxy.scrollTo(last.id, anchor: .bottom)
                    }
                }
            }
            .background(.thinMaterial, in: RoundedRectangle(cornerRadius: UntypeDesignTokens.cornerMedium, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: UntypeDesignTokens.cornerMedium, style: .continuous)
                    .strokeBorder(Color.primary.opacity(0.06))
            )
        }
    }

    private func timelineTurnView(_ turn: UntypeUITimelineTurn) -> some View {
        HStack(alignment: .top, spacing: 12) {
            VStack(alignment: .trailing, spacing: 2) {
                Text(turn.time)
                    .font(.system(size: 10.5, weight: .medium, design: .monospaced))
                    .foregroundStyle(.secondary)
                Text(turn.sealed ? "closed" : "open")
                    .font(.system(size: 9, weight: .semibold, design: .monospaced))
                    .foregroundStyle(turn.sealed ? Color.secondary : UntypeDesignTokens.accentAmber)
            }
            .frame(width: 44, alignment: .trailing)

            VStack(alignment: .leading, spacing: 6) {
                ForEach(turn.bubbles) { bubble in
                    timelineBubbleView(bubble)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private func conversationHistoryTurnView(_ turn: UntypeUIConversationHistoryTurn) -> some View {
        HStack(alignment: .top, spacing: 12) {
            // Left gutter: time + status
            VStack(alignment: .trailing, spacing: 3) {
                Text(turn.time)
                    .font(.system(size: 10.5, weight: .medium, design: .monospaced))
                    .foregroundStyle(.secondary)
                Text(turn.status)
                    .font(.system(size: 9, weight: .semibold, design: .monospaced))
                    .foregroundStyle(historyStatusColor(turn.status))
                    .textCase(.uppercase)
            }
            .frame(width: 56, alignment: .trailing)

            // Main column
            VStack(alignment: .leading, spacing: 6) {
                Text(turn.title)
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(.secondary)
                    .textCase(.uppercase)
                    .tracking(0.5)

                if let userText = turn.userText {
                    conversationHistorySection(
                        title: "User said",
                        status: "recorded",
                        text: userText,
                        copyKind: .raw,
                        accent: .secondary,
                        background: Color.primary.opacity(0.04)
                    )
                }
                ForEach(turn.records) { record in
                    conversationHistorySection(
                        title: record.label,
                        status: record.status,
                        text: record.text,
                        copyKind: record.kind == .issue ? nil : .processed,
                        accent: record.kind == .issue ? UntypeDesignTokens.warnGold : UntypeDesignTokens.accentAmber,
                        background: record.kind == .issue ? UntypeDesignTokens.warnGold.opacity(0.12) : UntypeDesignTokens.accentAmber.opacity(0.08)
                    )
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(10)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: UntypeDesignTokens.cornerMedium, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: UntypeDesignTokens.cornerMedium, style: .continuous)
                .strokeBorder(Color.primary.opacity(0.05))
        )
    }

    private func conversationHistorySection(
        title: String,
        status: String,
        text: String,
        copyKind: UntypeUITranscriptSectionCopyKind?,
        accent: Color,
        background: Color
    ) -> some View {
        let isLong = text.count > 280
        return Group {
            if isLong {
                DisclosureGroup {
                    Text(text)
                        .font(.system(size: 13))
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .textSelection(.enabled)
                        .padding(.top, 4)
                } label: {
                    historyRowHeader(title: title, status: status, accent: accent, preview: String(text.prefix(120)), copyText: text, copyKind: copyKind)
                }
                .padding(8)
                .background(background, in: RoundedRectangle(cornerRadius: UntypeDesignTokens.cornerSmall, style: .continuous))
            } else {
                VStack(alignment: .leading, spacing: 4) {
                    historyRowHeader(title: title, status: status, accent: accent, preview: nil, copyText: text, copyKind: copyKind)
                    Text(text)
                        .font(.system(size: 13))
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .textSelection(.enabled)
                }
                .padding(8)
                .background(background, in: RoundedRectangle(cornerRadius: UntypeDesignTokens.cornerSmall, style: .continuous))
            }
        }
    }

    private func historyRowHeader(
        title: String,
        status: String,
        accent: Color,
        preview: String?,
        copyText: String,
        copyKind: UntypeUITranscriptSectionCopyKind?
    ) -> some View {
        HStack(spacing: 8) {
            Text(title)
                .font(.system(size: 10.5, weight: .bold, design: .monospaced))
                .foregroundStyle(accent)
                .textCase(.uppercase)
                .tracking(0.5)
            if let preview {
                Text("· \(preview)")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.tail)
            }
            Spacer()
            if let copyKind {
                transcriptSectionCopyButton(text: copyText, kind: copyKind)
            }
            Text(status)
                .font(.system(size: 9.5, weight: .medium, design: .monospaced))
                .foregroundStyle(.secondary)
        }
    }

    private func historyStatusColor(_ status: String) -> Color {
        let lower = status.lowercased()
        if lower.contains("warn") || lower.contains("issue") || lower.contains("error") { return UntypeDesignTokens.warnGold }
        if lower.contains("closed") || lower.contains("done") || lower.contains("recorded") { return UntypeDesignTokens.accentAmber }
        return .secondary
    }

    private func timelineBubbleView(_ bubble: UntypeUITimelineBubble) -> some View {
        Group {
            switch bubble.kind {
            case .raw:
                HStack(alignment: .top, spacing: 8) {
                    Text("RAW")
                        .font(.system(size: 9.5, weight: .bold, design: .monospaced))
                        .foregroundStyle(.secondary)
                    Text(bubble.text)
                        .font(.system(size: 12.5))
                        .foregroundStyle(.secondary)
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    transcriptSectionCopyButton(text: bubble.text, kind: .raw)
                }
            case .processed:
                HStack(alignment: .top, spacing: 8) {
                    VStack(alignment: .leading, spacing: 4) {
                        if !bubble.label.isEmpty || !bubble.status.isEmpty {
                            HStack(spacing: 6) {
                                Text(bubble.label)
                                    .font(.system(size: 10, weight: .semibold, design: .monospaced))
                                    .foregroundStyle(UntypeDesignTokens.accentAmber)
                                    .textCase(.uppercase)
                                Text(bubble.status)
                                    .font(.system(size: 10, weight: .medium, design: .monospaced))
                                    .foregroundStyle(.secondary)
                            }
                        }
                        Text(bubble.text)
                            .font(.system(size: 14, weight: .medium))
                            .foregroundStyle(.primary)
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    transcriptSectionCopyButton(text: bubble.text, kind: .processed)
                }
                .padding(.leading, 10)
                .overlay(alignment: .leading) {
                    RoundedRectangle(cornerRadius: 1)
                        .fill(UntypeDesignTokens.accentAmber)
                        .frame(width: 2)
                }
            case .error:
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(UntypeDesignTokens.warnGold)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(bubble.label.isEmpty ? "Issue" : bubble.label)
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(UntypeDesignTokens.warnGold)
                            .textCase(.uppercase)
                        Text(bubble.text)
                            .font(.system(size: 13))
                            .foregroundStyle(.primary)
                            .textSelection(.enabled)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .padding(9)
                .background(UntypeDesignTokens.warnGold.opacity(0.12), in: RoundedRectangle(cornerRadius: UntypeDesignTokens.cornerSmall, style: .continuous))
            }
        }
    }

    @ViewBuilder
    private func transcriptSectionCopyButton(
        text: String,
        kind: UntypeUITranscriptSectionCopyKind
    ) -> some View {
        if UntypeUITranscriptSectionCopyPayload(kind: kind, text: text) != nil {
            Button {
                model.copyTranscriptSection(text, kind: kind)
            } label: {
                Image(systemName: "doc.on.doc")
                    .font(.system(size: 11.5, weight: .semibold))
                    .frame(width: 22, height: 22)
            }
            .buttonStyle(.borderless)
            .foregroundStyle(.secondary)
            .help("Copy \(kind.displayName)")
            .accessibilityLabel("Copy \(kind.displayName)")
        }
    }

    private func livePartialView(_ partial: UntypeUILivePartial) -> some View {
        HStack(alignment: .top, spacing: 12) {
            VStack(alignment: .center, spacing: 0) {
                UntypeStatusDot(tone: model.isRunning ? .recording : .off, size: 7)
                    .padding(.top, 5)
            }
            .frame(width: 44, alignment: .trailing)

            VStack(alignment: .leading, spacing: 4) {
                Text(model.isRunning ? "LIVE · PARTIAL" : "IDLE · WAITING")
                    .font(.system(size: 9.5, weight: .bold, design: .monospaced))
                    .foregroundStyle(model.isRunning ? UntypeDesignTokens.recordingRed : .secondary)
                    .tracking(0.7)
                Text(partial.text.isEmpty ? "Press the hotkey or click Start Listening to begin." : partial.text)
                    .font(.system(size: 14))
                    .italic(partial.text.isEmpty)
                    .foregroundStyle(partial.text.isEmpty ? Color.secondary : Color.primary)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
    }

    private var audioLevelLabel: String {
        let lower = model.audioStatus.lowercased()
        if let percentRange = lower.range(of: #"\d+%"#, options: .regularExpression) {
            return String(lower[percentRange])
        }
        if model.isRunning { return "live" }
        return "silent"
    }
}

@MainActor
private final class UntypeOverlayController: ObservableObject {
    private weak var model: UntypeUIModel?
    private var panel: NSPanel?
    private var hideTask: Task<Void, Never>?
    private let layout = UntypeOverlayLayout()
    @Published private var phase = "idle" {
        didSet {
            // Return and Esc belong to the app in front again as soon as
            // the overlay stops listening to a meeting's name.
            if phase != "naming" {
                namingKeys.stop()
                namingKeysActive = false
            }
        }
    }
    /// The processing line next to the text caret (shown while finalizing,
    /// where the focused control reports its caret).
    private let caretIndicator = CaretIndicatorController()
    /// The processing line is at the caret, so the overlay does not draw it.
    @Published fileprivate private(set) var processingShownAtCaret = false
    /// A short message shown in place of the waveform (selection hotkey
    /// refusals); nil during push-to-talk.
    @Published private(set) var notice: String?
    @Published private var operatorVersion = 0
    private var displayedGain: Float = 1
    private var lastTraceUpdate: TimeInterval?
    /// The chip under the mouse (its letter), for its tooltip; nil when the
    /// mouse is elsewhere.
    @Published fileprivate private(set) var hoveredChip: String?
    /// Frames of the chips in the overlay (top-left origin), reported by
    /// the view.
    fileprivate var chipFrames: [String: CGRect] = [:]
    /// The mouse is over the overlay (anywhere in its frame): the idle
    /// overlay brightens its chips and shows the drag handle.
    @Published fileprivate private(set) var pointerInside = false
    /// Start of the meeting being recorded (nil: none): the idle overlay
    /// then draws the meeting audio in red and stays on screen.
    @Published fileprivate private(set) var meetingStart: Date?
    /// The hover tray is open: it opens when the mouse is on an operator
    /// chip of the idle overlay and closes when the mouse leaves the overlay
    /// (or ⏺ starts a meeting, so the red trace shows at once). The empty
    /// area above the chips never opens it, so it stays click-through.
    @Published fileprivate private(set) var trayOpen = false
    /// What a click on the notice does (nil: the notice is not clickable).
    @Published fileprivate private(set) var noticeAction: (() -> Void)?
    /// The second line of a link notice (the meeting's name).
    @Published fileprivate private(set) var noticeDetail: String?
    /// Name / Rename on the saved card (nil: no such button).
    @Published fileprivate private(set) var noticeRenameAction: (() -> Void)?
    /// That button's word: "Name" until the meeting has a name, then "Rename".
    @Published fileprivate private(set) var noticeRenameLabel = "Name"
    /// The words heard so far while naming a meeting.
    @Published fileprivate private(set) var namingHeard = ""
    /// The calendar meeting the "starting now" card is about (nil: no card).
    @Published private(set) var reminderMeetingID: String?
    @Published fileprivate private(set) var reminderCaption = "Starting now"
    @Published fileprivate private(set) var reminderTitle = ""
    @Published fileprivate private(set) var reminderDetail = ""
    /// Listening has ended; the name is being made from the words.
    @Published fileprivate private(set) var namingWorking = false
    /// Cancel was chosen; the listening is being closed.
    @Published fileprivate private(set) var namingCancelling = false
    /// Return confirms and Esc cancels while naming (the keys are caught).
    @Published fileprivate private(set) var namingKeysActive = false
    /// A hands-free dictation turn: how to finish it, over the trace.
    @Published fileprivate private(set) var handsFreeHint: String?
    private lazy var namingKeys = UntypeReturnEscapeKeyTap { [weak self] confirm in
        dispatchToUI { [weak self] in
            if confirm {
                self?.finishNaming()
            } else {
                self?.cancelNaming()
            }
        }
    }
    private var displayedNamingGain: Float = 1
    private var lastNamingTraceUpdate: TimeInterval?
    private var displayedMeetingGain: Float = 1
    private var lastMeetingTraceUpdate: TimeInterval?
    /// Follows the mouse while the panel is on screen.
    private var mouseTimer: Timer?
    /// A drag of the handle in progress: where the mouse and the panel
    /// started.
    private var dragStart: (mouse: CGPoint, origin: CGPoint)?
    /// The key of the hover tray (the idle overlay's draggable background)
    /// in `hoveredChip`: the whole idle panel outside its chips and controls.
    fileprivate static let handleKey = "tray"
    /// Keys of the tray's controls in `chipFrames`/`hoveredChip`.
    fileprivate static let settingsKey = "settings"
    fileprivate static let transcriptionKey = "transcription"
    fileprivate static let attachKey = "attach"
    fileprivate static let meetingKey = "meeting"
    fileprivate static let noticeKey = "notice"
    fileprivate static let renameKey = "rename"
    fileprivate static let namingDoneKey = "naming.done"
    fileprivate static let namingCancelKey = "naming.cancel"
    fileprivate static let reminderRecordKey = "reminder.record"
    fileprivate static let reminderDismissKey = "reminder.dismiss"
    fileprivate static let translationKeyPrefix = "translate:"
    /// The pin shown on a hovered chip: `pin:R`.
    fileprivate static let pinKeyPrefix = "pin:"

    init(model: UntypeUIModel) {
        self.model = model
        caretIndicator.onVisibilityChange = { [weak self] visible in
            self?.processingShownAtCaret = visible
            self?.applyPanelVisibility()
        }
    }

    /// While the processing line is at the caret, the overlay steps back:
    /// invisible, or (kept on screen) its idle look.
    private func applyPanelVisibility() {
        let hidden = phase == "finalizing" && processingShownAtCaret && model?.settings.overlayAlwaysVisible != true
        let alpha: CGFloat = hidden ? 0 : 1
        if panel?.alphaValue != alpha {
            panel?.alphaValue = alpha
        }
    }

    private func updateCaretIndicator() {
        if phase == "finalizing" {
            caretIndicator.start()
        } else {
            caretIndicator.stop()
        }
        applyPanelVisibility()
    }

    /// Shows the push-to-talk pill. The text itself goes to the focused
    /// control; the pill only shows the phase and the microphone waveform.
    func show(phase: String) {
        hideTask?.cancel()
        self.phase = phase
        notice = nil
        noticeAction = nil
        noticeRenameAction = nil
        noticeDetail = nil
        reminderMeetingID = nil
        // The handle exists only while idle: a drag cut short by a turn
        // ends where the panel is.
        if phase != "idle", dragStart != nil {
            endDrag()
        }
        defer { updateCaretIndicator() }
        guard panel?.isVisible != true else {
            // Kept on screen while idle: follow the screen under the mouse,
            // unless the user placed it.
            if savedFrame() == nil, let panel, let screen = overlayScreen(), panel.screen != screen {
                panel.setFrame(layout.panelFrame(in: screen.visibleFrame), display: true)
            }
            return
        }
        // A fresh panel on every appearance: a long-lived hidden panel can
        // be left pinned to a single Space by the window server (seen with
        // the HyprMac window manager), and `orderFrontRegardless` then
        // shows it only on that Space despite `.canJoinAllSpaces`. A newly
        // created panel always joins every Space.
        panel?.close()
        panel = nil
        displayedGain = 1
        lastTraceUpdate = nil
        createPanel()
        if let panel, let frame = savedFrame() ?? overlayScreen().map({ layout.panelFrame(in: $0.visibleFrame) }) {
            panel.setFrame(frame, display: true)
        }
        panel?.orderFrontRegardless()
        startFollowingMouse()
    }

    /// Settings → General → "Keep overlay visible": shows the idle
    /// overlay, or hides it when it is idle.
    func applyAlwaysVisible() {
        guard phase == "idle" else {
            return
        }
        if model?.settings.overlayAlwaysVisible == true || meetingStart != nil {
            show(phase: "idle")
        } else {
            hideNow()
        }
    }

    func refreshOperators() {
        operatorVersion += 1
    }

    /// Shown over the recording trace while a tapped turn records
    /// hands-free; nil removes it.
    func setHandsFreeHint(_ hint: String?) {
        if handsFreeHint != hint {
            handsFreeHint = hint
        }
    }

    /// A meeting recording started (its start) or ended (nil).
    func setMeeting(start: Date?) {
        meetingStart = start
        if start != nil {
            trayOpen = false
        }
        displayedMeetingGain = 1
        lastMeetingTraceUpdate = nil
        if start != nil {
            if panel?.isVisible != true {
                show(phase: "idle")
            }
        } else if phase == "idle", model?.settings.overlayAlwaysVisible != true {
            hideNow()
        }
    }

    func refreshTheme() {
        operatorVersion += 1
    }

    /// Shows the pill with `text` (and the operator chips) for a moment;
    /// with an `action`, the pill is a link that runs it.
    func showNotice(
        _ text: String,
        detail: String? = nil,
        seconds: Double = 2.5,
        action: (() -> Void)? = nil,
        renameAction: (() -> Void)? = nil,
        renameLabel: String = "Name"
    ) {
        show(phase: "notice")
        notice = text
        noticeDetail = detail
        noticeAction = action
        noticeRenameAction = renameAction
        noticeRenameLabel = renameLabel
        hideAfterDelay(nanoseconds: UInt64(seconds * 1_000_000_000))
    }

    fileprivate func performRenameAction() {
        noticeRenameAction?()
    }

    /// A meeting of the calendar starts: its name, Record and Dismiss. The
    /// model takes the card away (recorded, dismissed, or no longer due).
    func showReminder(id: String, caption: String, title: String, detail: String) {
        trayOpen = false
        show(phase: "reminder")
        reminderCaption = caption
        reminderTitle = title
        reminderDetail = detail
        reminderMeetingID = id
    }

    func updateReminderCaption(_ caption: String) {
        if reminderCaption != caption {
            reminderCaption = caption
        }
    }

    fileprivate func recordReminder() {
        model?.recordRemindedMeeting()
    }

    fileprivate func dismissReminder() {
        model?.dismissReminder()
    }

    /// Listening to the spoken name of a meeting: stays until it ends.
    /// Return confirms and Esc cancels, like the card's two buttons.
    func showNaming() {
        show(phase: "naming")
        namingHeard = ""
        namingWorking = false
        namingCancelling = false
        displayedNamingGain = 1
        lastNamingTraceUpdate = nil
        namingKeysActive = namingKeys.start()
    }

    /// The words recognized so far, shown on the naming card as they come.
    func setNamingHeard(_ text: String) {
        guard phase == "naming", !namingWorking, namingHeard != text else {
            return
        }
        namingHeard = text
    }

    /// Listening is over: the card keeps the words and says the name is
    /// being made (until the saved card replaces it).
    func showNamingWorking(heard: String) {
        if phase != "naming" {
            show(phase: "naming")
        }
        namingHeard = heard
        namingCancelling = false
        beginNamingWork()
        hideAfterDelay(nanoseconds: 30_000_000_000)
    }

    private func beginNamingWork() {
        namingWorking = true
        namingKeys.stop()
        namingKeysActive = false
    }

    /// Done (or Return): the card answers at once, before the last words
    /// come back from the recognizer.
    fileprivate func finishNaming() {
        guard phase == "naming", !namingWorking else {
            return
        }
        beginNamingWork()
        model?.finishMeetingNaming()
    }

    fileprivate func cancelNaming() {
        guard phase == "naming", !namingWorking else {
            return
        }
        namingCancelling = true
        beginNamingWork()
        model?.cancelMeetingNaming()
    }

    fileprivate func namingTrace(count: Int, at time: TimeInterval) -> [Float] {
        let elapsed = lastNamingTraceUpdate.map { time - $0 } ?? 0
        lastNamingTraceUpdate = time
        guard let samples = model?.meetingNamer.waveform.window(count: count, at: time) else {
            return []
        }
        let peak = samples.reduce(Float(0)) { max($0, abs($1)) }
        displayedNamingGain = UntypeWaveform.smoothed(
            previous: displayedNamingGain,
            target: UntypeWaveform.gain(forPeak: peak),
            elapsed: elapsed
        )
        return samples.map { min(1, max(-1, $0 * displayedNamingGain)) }
    }

    /// The translation targets offered in the tray: the dictation languages
    /// chosen in Settings.
    fileprivate var translationLanguages: [String] {
        model?.settings.languages ?? []
    }

    fileprivate func performNoticeAction() {
        let action = noticeAction
        hideNow()
        action?()
    }

    func hideAfterDelay(nanoseconds: UInt64 = 1_200_000_000) {
        hideTask?.cancel()
        hideTask = Task.detached { [weak self] in
            try? await Task.sleep(nanoseconds: nanoseconds)
            // A replaced timer (a newer notice) must not hide the overlay.
            guard !Task.isCancelled else {
                return
            }
            dispatchToUI { [weak self] in
                guard let self else {
                    return
                }
                // A card with buttons stays while the mouse is on it.
                if noticeAction != nil, pointerInside {
                    hideAfterDelay(nanoseconds: 2_000_000_000)
                    return
                }
                hideNow()
            }
        }
    }

    func hideNow() {
        hideTask?.cancel()
        phase = "idle"
        notice = nil
        noticeAction = nil
        noticeRenameAction = nil
        noticeDetail = nil
        reminderMeetingID = nil
        updateCaretIndicator()
        if model?.settings.overlayAlwaysVisible == true || meetingStart != nil {
            if panel?.isVisible != true {
                show(phase: "idle")
            }
            return
        }
        stopFollowingMouse()
        panel?.orderOut(nil)
    }

    func destroy() {
        hideTask?.cancel()
        namingKeys.stop()
        caretIndicator.stop()
        stopFollowingMouse()
        panel?.close()
        panel = nil
    }

    /// The panel ignores the mouse except over a chip, so the rest of it
    /// (transparent around the trace) never blocks clicks to the window
    /// behind. The window server does not let clicks through transparent
    /// pixels, and a panel that ignores the mouse gets no mouse events, so
    /// the position is polled.
    private func startFollowingMouse() {
        stopFollowingMouse()
        let timer = Timer(timeInterval: 1.0 / 30.0, repeats: true) { [weak self] _ in
            dispatchToUI { [weak self] in
                self?.followMouse()
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        mouseTimer = timer
        followMouse()
    }

    private func stopFollowingMouse() {
        mouseTimer?.invalidate()
        mouseTimer = nil
        setHoveredChip(nil)
        setPointerInside(false)
    }

    private func followMouse() {
        guard let panel, panel.isVisible, panel.alphaValue > 0 else {
            setHoveredChip(nil)
            setPointerInside(false)
            return
        }
        let mouse = NSEvent.mouseLocation
        let frame = panel.frame
        setPointerInside(frame.contains(mouse))
        guard frame.contains(mouse) else {
            setHoveredChip(nil)
            return
        }
        let location = CGPoint(x: mouse.x - frame.minX, y: frame.maxY - mouse.y)
        // A chip or tray control wins; elsewhere on the idle overlay the
        // mouse is on the tray (drawn there while the pointer is inside).
        // With the tray closed only the chips and the (invisible) Record spot
        // react; the tray's other controls wait until it is open.
        let touched = chipFrames.filter { key, frame in
            let hidden = !trayOpen && (key.hasPrefix(Self.translationKeyPrefix) || key == Self.settingsKey || key == Self.transcriptionKey || key == Self.attachKey || key.hasPrefix(Self.pinKeyPrefix))
            return !hidden && frame.insetBy(dx: -3, dy: -3).contains(location)
        }.map(\.key)
        // A pin sits on its chip's corner and wins over it.
        let control = touched.first { $0.hasPrefix(Self.pinKeyPrefix) } ?? touched.sorted().first
        if phase == "idle", !trayOpen, let control,
           control.count == 1 || (control == Self.meetingKey && meetingStart == nil) {
            trayOpen = true
        }
        setHoveredChip(control ?? (phase == "idle" && trayOpen ? Self.handleKey : nil))
    }

    /// The place the user dragged the overlay to, while it is still on a
    /// screen (a disconnected display falls back to the default place).
    private func savedFrame() -> CGRect? {
        guard let position = model?.settings.overlayPosition else {
            return nil
        }
        let frame = CGRect(x: position.x, y: position.y, width: layout.width, height: layout.height)
        let center = CGPoint(x: frame.midX, y: frame.midY)
        guard NSScreen.screens.contains(where: { $0.frame.contains(center) }) else {
            return nil
        }
        return frame
    }

    fileprivate func beginDrag() {
        guard let panel else {
            return
        }
        dragStart = (NSEvent.mouseLocation, panel.frame.origin)
    }

    fileprivate func continueDrag() {
        guard let panel, let dragStart else {
            return
        }
        let mouse = NSEvent.mouseLocation
        panel.setFrameOrigin(CGPoint(
            x: dragStart.origin.x + mouse.x - dragStart.mouse.x,
            y: dragStart.origin.y + mouse.y - dragStart.mouse.y
        ))
    }

    fileprivate func endDrag() {
        guard let panel, let start = dragStart else {
            return
        }
        dragStart = nil
        let origin = panel.frame.origin
        if origin != start.origin {
            model?.setOverlayPosition(UntypeOverlayPosition(x: Double(origin.x), y: Double(origin.y)))
        }
        followMouse()
    }

    /// Double-click on the handle: back to the bottom centre.
    func resetPosition() {
        dragStart = nil
        model?.setOverlayPosition(nil)
        if let panel, let screen = overlayScreen() {
            panel.setFrame(layout.panelFrame(in: screen.visibleFrame), display: true)
        }
    }

    private func setPointerInside(_ inside: Bool) {
        // A drag keeps the handle on screen even when it outruns the panel.
        guard dragStart == nil, pointerInside != inside else {
            return
        }
        pointerInside = inside
        if !inside {
            trayOpen = false
        }
    }

    private func setHoveredChip(_ chip: String?) {
        // A drag keeps the mouse even when it outruns the handle.
        guard dragStart == nil else {
            return
        }
        if hoveredChip != chip {
            hoveredChip = chip
        }
        let ignores = chip == nil
        if panel?.ignoresMouseEvents != ignores {
            panel?.ignoresMouseEvents = ignores
        }
    }

    private func createPanel() {
        let panel = NSPanel(
            contentRect: NSRect(x: 0, y: 0, width: layout.width, height: layout.height),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        panel.level = .statusBar
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        panel.isOpaque = false
        panel.backgroundColor = .clear
        // Only the operator chips take clicks (see `followMouse`). The panel
        // never becomes key, so a click leaves the focus in the app being
        // dictated into.
        panel.ignoresMouseEvents = true
        panel.becomesKeyOnlyIfNeeded = true
        panel.hidesOnDeactivate = false
        panel.isReleasedWhenClosed = false
        panel.hasShadow = false
        panel.animationBehavior = .utilityWindow
        let hostingView = UntypeOverlayHostingView(rootView: UntypeOverlayView(controller: self))
        hostingView.controller = self
        hostingView.frame = NSRect(x: 0, y: 0, width: layout.width, height: layout.height)
        hostingView.autoresizingMask = [.width, .height]
        hostingView.wantsLayer = true
        hostingView.layer?.masksToBounds = true
        panel.contentView = hostingView
        self.panel = panel
    }

    private func overlayScreen() -> NSScreen? {
        let mouseLocation = NSEvent.mouseLocation
        return NSScreen.screens.first { $0.frame.contains(mouseLocation) } ?? NSScreen.main
    }

    fileprivate var overlayPhase: String {
        phase
    }

    fileprivate var overlaySize: CGSize {
        CGSize(width: layout.width, height: layout.height)
    }

    /// One frame of the trace, `count` points in -1...1. Recording draws the
    /// real microphone signal with automatic gain, so quiet speech still swings
    /// to full height; processing (the models refining, translating or
    /// answering) draws a clearly visible travelling, breathing wave that
    /// stays until the turn is delivered.
    fileprivate func oscilloscopeTrace(count: Int, at time: TimeInterval) -> [Float] {
        let elapsed = lastTraceUpdate.map { time - $0 } ?? 0
        lastTraceUpdate = time
        guard phase == "recording", let buffer = model?.microphoneWaveform else {
            let amplitude = 0.28 + 0.10 * sin(Float(time) * 2.4)
            return (0..<count).map { index in
                let x = Float(index) / Float(max(1, count - 1))
                let envelope = sin(x * .pi)
                return amplitude * envelope * sin(x * 2 * .pi * 4 - Float(time) * 6)
            }
        }
        let samples = buffer.window(count: count, at: time)
        let peak = samples.reduce(Float(0)) { max($0, abs($1)) }
        displayedGain = UntypeWaveform.smoothed(
            previous: displayedGain,
            target: UntypeWaveform.gain(forPeak: peak),
            elapsed: elapsed
        )
        return samples.map { min(1, max(-1, $0 * displayedGain)) }
    }

    /// One frame of the meeting trace: the microphone and the call's sound
    /// together, with the same automatic gain as the dictation trace.
    fileprivate func meetingTrace(count: Int, at time: TimeInterval) -> [Float] {
        let elapsed = lastMeetingTraceUpdate.map { time - $0 } ?? 0
        lastMeetingTraceUpdate = time
        guard let recorder = model?.meetingRecorder else {
            return []
        }
        let mic = recorder.micWaveform.window(count: count, at: time)
        let call = recorder.callWaveform.window(count: count, at: time)
        let samples = (0..<max(mic.count, call.count)).map { index in
            (index < mic.count ? mic[index] : 0) + (index < call.count ? call[index] : 0)
        }
        let peak = samples.reduce(Float(0)) { max($0, abs($1)) }
        displayedMeetingGain = UntypeWaveform.smoothed(
            previous: displayedMeetingGain,
            target: UntypeWaveform.gain(forPeak: peak),
            elapsed: elapsed
        )
        return samples.map { min(1, max(-1, $0 * displayedMeetingGain)) }
    }

    fileprivate var meetingSilenceMinutes: Int {
        model?.settings.meeting.silenceMinutes ?? MeetingPreferences.defaultSilenceMinutes
    }

    fileprivate func toggleMeeting() {
        model?.toggleMeetingRecording()
    }

    /// The operators the user can toggle while holding push-to-talk (R/T/A/F/S/L/W/X/C/I
    /// keys, or a click on the chip), shown under the trace.
    fileprivate var operatorSnapshot: [(label: String, name: String, enabled: Bool)] {
        guard let settings = model?.settings else {
            return []
        }
        let all: [(label: String, name: String, enabled: Bool)] = [
            ("R", "Refine", settings.refine),
            ("T", "Translate", settings.translate),
            ("A", "Ask", settings.ask),
            ("F", "Follow-up", settings.followup),
            ("S", "Selection", settings.selection),
            ("L", "Alt LLM", settings.alternative),
            ("W", "Screenshot", settings.screenshot),
            ("X", "Window text", settings.windowText),
            ("C", "Clipboard", settings.clipboard),
            ("I", "Focused input", settings.focusedInput)
        ]
        // The experimental operators only while they are switched on.
        return all.filter { item in
            OperatorKey.hotkeyKey(item.label).map(settings.isAvailable) ?? true
        }
    }

    /// What a dictation does with the operators as they are now.
    fileprivate var summary: UntypeOverlaySummary? {
        guard let settings = model?.settings else {
            return nil
        }
        return UntypeOverlaySummary(
            refine: settings.refine,
            translate: settings.translate,
            ask: settings.ask,
            followup: settings.followup,
            selection: settings.selection,
            alternative: settings.alternative,
            screenshot: settings.screenshot,
            clipboard: settings.clipboard,
            focusedInput: settings.focusedInput,
            translationPolicy: settings.translationPolicy
        )
    }

    /// The chips the idle overlay shows at rest (empty: all).
    fileprivate var pinnedOperators: [String] {
        model?.settings.pinnedOperators ?? []
    }

    fileprivate func togglePin(letter: String) {
        model?.togglePinnedOperator(letter)
    }

    /// A click on an operator chip: the same as its key while holding
    /// push-to-talk.
    fileprivate func toggleOperator(letter: String) {
        guard let key = OperatorKey.hotkeyKey(letter) else {
            return
        }
        model?.toggleOperator(key)
    }

    /// The language Translate turns the text into (`TranslationPolicy` raw value).
    fileprivate var translationPolicy: String {
        model?.settings.translationPolicy ?? TranslationPolicy.opposite.rawValue
    }

    /// The tray's translation-direction buttons: the same setting as the
    /// menu-bar dropdown's "Translate to".
    fileprivate func setTranslationPolicy(_ policy: TranslationPolicy) {
        guard let model, model.canReshapeSession, model.settings.translationPolicy != policy.rawValue else {
            return
        }
        model.update(UntypeUISettingsPatch(translationPolicy: policy.rawValue))
    }

    fileprivate func openSettings() {
        model?.showSettingsWindow?(nil)
    }

    fileprivate func openTranscriptionWindow() {
        model?.showTranscriptionWindow?()
    }

    fileprivate func attachClipboard() {
        model?.attachClipboardToMeeting()
    }
}

/// Clicks act at once although the overlay panel is never the key window.
/// A press on the hover tray outside its controls moves the panel; a
/// double-click there puts it back in its default place.
private final class UntypeOverlayHostingView<Content: View>: NSHostingView<Content> {
    weak var controller: UntypeOverlayController?
    private var dragging = false

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool {
        true
    }

    override func mouseDown(with event: NSEvent) {
        guard let controller, controller.hoveredChip == UntypeOverlayController.handleKey else {
            super.mouseDown(with: event)
            return
        }
        if event.clickCount == 2 {
            controller.resetPosition()
        } else {
            dragging = true
            controller.beginDrag()
        }
    }

    override func mouseDragged(with event: NSEvent) {
        guard dragging else {
            super.mouseDragged(with: event)
            return
        }
        controller?.continueDrag()
    }

    override func mouseUp(with event: NSEvent) {
        guard dragging else {
            super.mouseUp(with: event)
            return
        }
        dragging = false
        controller?.endDrag()
    }
}

/// Frames of the overlay's operator chips, by letter, in the overlay's
/// coordinate space.
private struct UntypeOverlayChipFrames: PreferenceKey {
    static let defaultValue: [String: CGRect] = [:]

    static func reduce(value: inout [String: CGRect], nextValue: () -> [String: CGRect]) {
        value.merge(nextValue()) { $1 }
    }
}

@MainActor
private struct UntypeOverlayView: View {
    @ObservedObject var controller: UntypeOverlayController

    /// Seconds of signal across the width: dense enough to look like a
    /// recorded voice waveform, short enough to react instantly.
    private static let visibleSeconds = 0.35
    private static let traceColor = Color(.sRGB, red: 0.23, green: 0.44, blue: 0.90, opacity: 1)

    private static let coordinateSpace = "untype-overlay"
    /// Opacity of the chips while idle and not hovered.
    private static let restingChipOpacity = 0.9

    @State private var frames: [String: CGRect] = [:]

    private var isRecording: Bool {
        controller.overlayPhase.lowercased() == "recording"
    }

    /// Not dictating; on screen only with "Keep overlay visible".
    private var isIdle: Bool {
        let phase = controller.overlayPhase.lowercased()
        return phase == "idle" || (phase == "finalizing" && controller.processingShownAtCaret)
    }

    /// The chip under the mouse, for its tooltip.
    private var hoveredChip: (label: String, name: String, enabled: Bool)? {
        guard let letter = controller.hoveredChip else {
            return nil
        }
        return controller.operatorSnapshot.first { $0.label == letter }
    }

    /// What each operator does, one short line under its name.
    private static let operatorHints: [String: String] = [
        "R": "Cleans up grammar, punctuation, wording",
        "T": "Translates into the target language",
        "A": "Inserts the answer to your question",
        "F": "Ask continues the last conversation",
        "S": "Uses the text selected in the app",
        "L": "Uses your alternative model",
        "W": "Adds a screenshot of the front window",
        "X": "Adds the whole text of the front window",
        "C": "Also copies the result to the clipboard",
        "I": "Types the result where your cursor is"
    ]

    /// The tray's translation-direction buttons: short label, tooltip.
    private static let translationChoices: [(policy: TranslationPolicy, language: String, label: String, title: String, detail: String)] = [
        (.opposite, "", "⇄", "Opposite language", "Greek becomes English, English becomes Greek"),
        (.toEnglish, "en", "EN", "To English", "Translate turns the text into English"),
        (.toGreek, "el", "EL", "To Greek", "Translate turns the text into Greek")
    ]

    /// The targets for the languages chosen in Settings (both with "auto").
    private var offeredTranslationChoices: [(policy: TranslationPolicy, language: String, label: String, title: String, detail: String)] {
        let languages = controller.translationLanguages
        let auto = languages.contains("auto")
        return Self.translationChoices.filter { choice in
            // Opposite needs both languages; a fixed target needs its own.
            choice.policy == .opposite
                ? auto || (languages.contains("el") && languages.contains("en"))
                : auto || languages.contains(choice.language)
        }
    }

    private static let meetingColor = Color(.sRGB, red: 0.92, green: 0.26, blue: 0.24, opacity: 1)

    private var isMeeting: Bool {
        controller.meetingStart != nil
    }

    /// The tooltip: the operator's name and what it does (or the
    /// tray control under the mouse).
    private var tooltip: (title: String, detail: String?)? {
        if controller.hoveredChip == UntypeOverlayController.settingsKey {
            return ("Settings", nil)
        }
        if controller.hoveredChip == UntypeOverlayController.transcriptionKey {
            return ("Transcription window", "The meeting's transcript, live")
        }
        if controller.hoveredChip == UntypeOverlayController.attachKey {
            return ("Attach clipboard", "Text, a screenshot or copied files, at this moment of the meeting")
        }
        // The cards' buttons are labelled (and show their key): a tooltip
        // would only cover the card.
        if controller.hoveredChip == UntypeOverlayController.meetingKey {
            return isMeeting
                ? ("Stop meeting recording", "Saves the transcript")
                : ("Record meeting", "Both sides of the call · stops after \(controller.meetingSilenceMinutes) min of silence")
        }
        if let key = controller.hoveredChip, key.hasPrefix(UntypeOverlayController.translationKeyPrefix),
           let choice = Self.translationChoices.first(where: { UntypeOverlayController.translationKeyPrefix + $0.policy.rawValue == key }) {
            return (choice.title, choice.detail)
        }
        if let key = controller.hoveredChip, key.hasPrefix(UntypeOverlayController.pinKeyPrefix) {
            let letter = String(key.dropFirst(UntypeOverlayController.pinKeyPrefix.count))
            let name = controller.operatorSnapshot.first { $0.label == letter }?.name ?? letter
            return controller.pinnedOperators.contains(letter)
                ? ("Unpin \(name)", "Shown only when the mouse is on the overlay")
                : ("Pin \(name)", "Always shown, also at rest")
        }
        guard let item = hoveredChip else {
            return nil
        }
        return (item.name, Self.operatorHints[item.label])
    }

    /// The hover tray appears only on an idle overlay under the mouse:
    /// while dictating or processing, the overlay is not moved or set up.
    private var showsTray: Bool {
        controller.overlayPhase.lowercased() == "idle" && controller.trayOpen
    }

    /// A card (saved, naming) or a notice has the attention.
    private var showsCard: Bool {
        controller.overlayPhase == "naming" || controller.overlayPhase == "reminder" || controller.notice != nil
    }

    /// The chips rest (a touch dimmer, still readable on any window behind)
    /// on the idle overlay until the mouse opens the tray, and under a card.
    private var chipsRest: Bool {
        (isIdle && !controller.trayOpen) || showsCard
    }

    private var chipOpacity: Double {
        chipsRest ? Self.restingChipOpacity : 1
    }

    /// At rest (idle or under a card, the mouse away from the overlay) only
    /// the pinned chips show, and any chip that is on; while dictating, or
    /// as soon as the mouse enters the overlay, all of them.
    private var chipsCollapsed: Bool {
        (isIdle || showsCard) && !controller.trayOpen && !controller.pointerInside
    }

    private var shownOperators: [(label: String, name: String, enabled: Bool)] {
        let all = controller.operatorSnapshot
        let pinned = controller.pinnedOperators
        guard chipsCollapsed, !pinned.isEmpty else {
            return all
        }
        return all.filter { pinned.contains($0.label) || $0.enabled }
    }

    /// The pin on the hovered chip's corner (only in the open tray).
    private func pinBadge(_ letter: String) -> some View {
        let key = UntypeOverlayController.pinKeyPrefix + letter
        let pinned = controller.pinnedOperators.contains(letter)
        let hovered = controller.hoveredChip == key
        return Button {
            controller.togglePin(letter: letter)
        } label: {
            Image(systemName: pinned ? "pin.fill" : "pin")
                .font(.system(size: 6.5, weight: .bold))
                .foregroundStyle(pinned ? Color.black.opacity(0.85) : Color.white)
                .frame(width: 13, height: 13)
                .background(Circle().fill(pinned ? Color.white : Color(white: 0.08)))
                .overlay(Circle().strokeBorder(Color.white.opacity(hovered ? 0.95 : 0.5), lineWidth: 1))
        }
        .buttonStyle(.plain)
        .contentShape(Circle())
        .background(hitFrame(key))
        .offset(x: 8, y: -9)
        .accessibilityLabel(pinned ? "Unpin" : "Pin")
    }

    /// The tray's two lines: the control under the mouse (what it is, what
    /// it does), otherwise what a dictation does now.
    private var trayStatus: (title: String, detail: String?)? {
        if let item = hoveredChip {
            let pinned = controller.pinnedOperators.contains(item.label) ? " · pinned" : ""
            return (item.name + pinned, Self.operatorHints[item.label])
        }
        if let tooltip {
            return tooltip
        }
        return controller.summary.map { ($0.action, $0.detail) }
    }

    /// The tooltip's top-left corner: centred over the hovered chip (under
    /// it when there is no room above, as for the tray's top row), kept
    /// inside the overlay.
    private func tooltipX(width: CGFloat, over anchor: CGRect) -> CGFloat {
        min(max(2, anchor.midX - width / 2), controller.overlaySize.width - 2 - width)
    }

    private func tooltipY(height: CGFloat, over anchor: CGRect) -> CGFloat {
        let above = anchor.minY - 3 - height
        return above >= 0 ? above : anchor.maxY + 3
    }

    /// Reports a hit-testable frame under `key` (see `followMouse`).
    private func hitFrame(_ key: String) -> some View {
        GeometryReader { proxy in
            Color.clear.preference(
                key: UntypeOverlayChipFrames.self,
                value: [key: proxy.frame(in: .named(Self.coordinateSpace))]
            )
        }
    }

    // MARK: Cards (recording a meeting, saved, naming)

    private static let savedColor = Color(.sRGB, red: 0.30, green: 0.80, blue: 0.46, opacity: 1)

    /// The shared card: one dark pill holding a status and its buttons.
    private func card<Content: View>(@ViewBuilder _ content: () -> Content) -> some View {
        HStack(spacing: 7) {
            content()
        }
        .padding(.leading, 12)
        .padding(.trailing, 6)
        .frame(height: 36)
        .background(Capsule(style: .continuous).fill(Color(white: 0.08).opacity(0.94)))
        .overlay(Capsule(style: .continuous).strokeBorder(Color.white.opacity(0.10), lineWidth: 1))
        .shadow(color: .black.opacity(0.35), radius: 6, y: 2)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    /// A softly pulsing status dot.
    private func pulsingDot(_ color: Color, at time: TimeInterval) -> some View {
        Circle()
            .fill(color)
            .frame(width: 7, height: 7)
            .opacity(0.55 + 0.45 * (0.5 + 0.5 * sin(time * 4)))
            .shadow(color: color.opacity(0.7), radius: 3)
    }

    /// The trace as a few rounded level bars, centred on the middle line.
    private func levelBars(_ trace: [Float], color: Color, bars: Int = 16) -> some View {
        Canvas { canvas, size in
            guard trace.count >= bars else {
                return
            }
            let width: CGFloat = 2.5
            let gap = (size.width - CGFloat(bars) * width) / CGFloat(bars - 1)
            let bucket = trace.count / bars
            for index in 0..<bars {
                let slice = trace[(index * bucket)..<((index + 1) * bucket)]
                let level = CGFloat(slice.reduce(Float(0)) { max($0, abs($1)) })
                let height = max(3, level * size.height)
                let rect = CGRect(x: CGFloat(index) * (width + gap), y: (size.height - height) / 2, width: width, height: height)
                canvas.fill(Path(roundedRect: rect, cornerRadius: width / 2), with: .color(color))
            }
        }
    }

    /// Headline and a dimmer second line.
    private func cardText(_ headline: String, _ detail: String?) -> some View {
        VStack(alignment: .leading, spacing: 1) {
            Text(headline)
                .font(.system(size: 11, weight: .semibold, design: .rounded).monospacedDigit())
                .foregroundStyle(Color.white)
            if let detail {
                Text(detail)
                    .font(.system(size: 9.5, weight: .medium, design: .rounded))
                    .foregroundStyle(Color.white.opacity(0.6))
            }
        }
        .lineLimit(1)
        .truncationMode(.tail)
    }

    private func roundButton(_ symbol: String, key: String, fill: Color, label: String, action: @escaping () -> Void) -> some View {
        let hovered = controller.hoveredChip == key
        return Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 9.5, weight: .heavy))
                .foregroundStyle(Color.white)
                .frame(width: 24, height: 24)
                .background(Circle().fill(fill))
                .overlay(Circle().fill(Color.white.opacity(hovered ? 0.18 : 0)))
        }
        .buttonStyle(.plain)
        .contentShape(Circle())
        .background(hitFrame(key))
        .accessibilityLabel(label)
    }

    private static func elapsed(_ seconds: Int) -> String {
        seconds >= 3600
            ? String(format: "%d:%02d:%02d", seconds / 3600, seconds / 60 % 60, seconds % 60)
            : String(format: "%d:%02d", seconds / 60, seconds % 60)
    }

    /// Recording a meeting: pulsing red dot, elapsed time, level bars, stop.
    private var meetingCard: some View {
        card {
            TimelineView(.animation(minimumInterval: 1.0 / 30.0)) { context in
                let now = ProcessInfo.processInfo.systemUptime
                let count = Int(Self.visibleSeconds * UntypeWaveformBuffer.pointsPerSecond)
                let seconds = Int(context.date.timeIntervalSince(controller.meetingStart ?? context.date))
                HStack(spacing: 7) {
                    pulsingDot(Self.meetingColor, at: now)
                    cardText(Self.elapsed(max(0, seconds)), "Recording")
                        .frame(width: 52, alignment: .leading)
                    levelBars(controller.meetingTrace(count: count, at: now), color: Self.meetingColor)
                        .frame(width: 76, height: 18)
                }
            }
            roundButton("stop.fill", key: UntypeOverlayController.meetingKey, fill: Self.meetingColor, label: "Stop recording the meeting") {
                controller.toggleMeeting()
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Recording a meeting")
    }

    /// The taller card (saved, naming): room for two lines of text next to
    /// two stacked, labelled buttons.
    private func tallCard<Content: View>(@ViewBuilder _ content: () -> Content) -> some View {
        HStack(spacing: 8) {
            content()
        }
        .padding(.leading, 11)
        .padding(.trailing, 5)
        .frame(height: 51)
        .background(RoundedRectangle(cornerRadius: 14, style: .continuous).fill(Color(white: 0.08).opacity(0.94)))
        .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).strokeBorder(Color.white.opacity(0.10), lineWidth: 1))
        .padding(.horizontal, 3)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    /// A small status line (what the card is about) over its main text.
    private func cardCaption(_ text: String, color: Color) -> some View {
        Text(text)
            .font(.system(size: 9.5, weight: .semibold, design: .rounded))
            .foregroundStyle(color)
            .lineLimit(1)
    }

    /// The card's main text: up to two lines, shrinking a little before it
    /// is cut, so a name is read in full.
    private func cardBody(_ text: String, color: Color = .white, truncation: Text.TruncationMode = .tail) -> some View {
        Text(text)
            .font(.system(size: 11, weight: .semibold, design: .rounded))
            .foregroundStyle(color)
            .lineLimit(2)
            .minimumScaleFactor(0.82)
            .truncationMode(truncation)
            .multilineTextAlignment(.leading)
            .fixedSize(horizontal: false, vertical: true)
    }

    /// A labelled button of the tall cards, with the key that does the same
    /// (`keySymbol`, an SF Symbol, or `keyText`).
    private func pillButton(
        _ title: String,
        keySymbol: String? = nil,
        keyText: String? = nil,
        key: String,
        fill: Color,
        label: String,
        action: @escaping () -> Void
    ) -> some View {
        let hovered = controller.hoveredChip == key
        return Button(action: action) {
            HStack(spacing: 3) {
                Text(title)
                    .font(.system(size: 10, weight: .bold, design: .rounded))
                    .foregroundStyle(Color.white)
                if let keySymbol {
                    Image(systemName: keySymbol)
                        .font(.system(size: 7.5, weight: .heavy))
                        .foregroundStyle(Color.white.opacity(0.7))
                }
                if let keyText {
                    Text(keyText)
                        .font(.system(size: 8, weight: .semibold, design: .rounded))
                        .foregroundStyle(Color.white.opacity(0.6))
                }
            }
            .frame(width: 62, height: 19)
            .background(Capsule(style: .continuous).fill(fill))
            .overlay(Capsule(style: .continuous).fill(Color.white.opacity(hovered ? 0.16 : 0)))
        }
        .buttonStyle(.plain)
        .contentShape(Capsule(style: .continuous))
        .background(hitFrame(key))
        .accessibilityLabel(label)
    }

    private static let quietFill = Color.white.opacity(0.14)

    /// Saved or renamed: what happened, the meeting's name in full, Open and
    /// Name / Rename.
    private func savedCard(_ headline: String) -> some View {
        tallCard {
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 4) {
                    Image(systemName: "checkmark.circle.fill")
                        .font(.system(size: 9.5, weight: .semibold))
                        .foregroundStyle(Self.savedColor)
                    cardCaption(headline, color: Self.savedColor)
                }
                if let name = controller.noticeDetail {
                    cardBody(name)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            VStack(spacing: 4) {
                pillButton("Open", key: UntypeOverlayController.noticeKey, fill: Self.quietFill, label: "Show the meeting's files in Finder") {
                    controller.performNoticeAction()
                }
                if controller.noticeRenameAction != nil {
                    let word = controller.noticeRenameLabel
                    pillButton(word, key: UntypeOverlayController.renameKey, fill: Self.quietFill, label: "\(word) the meeting by voice") {
                        controller.performRenameAction()
                    }
                }
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel([headline, controller.noticeDetail].compactMap { $0 }.joined(separator: ": "))
    }

    /// A meeting of the calendar is on: "Starting now" (then "Started 12 min
    /// ago"), its name and who is invited; it stays for the whole meeting.
    /// Record starts recording it, Dismiss puts the card away for good.
    private var reminderCard: some View {
        tallCard {
            VStack(alignment: .leading, spacing: 2) {
                TimelineView(.animation(minimumInterval: 1.0 / 30.0)) { _ in
                    HStack(spacing: 5) {
                        pulsingDot(Self.meetingColor, at: ProcessInfo.processInfo.systemUptime)
                        cardCaption("\(controller.reminderCaption) · \(controller.reminderDetail)", color: Color.white.opacity(0.75))
                    }
                }
                cardBody(controller.reminderTitle)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            VStack(spacing: 4) {
                pillButton("Record", key: UntypeOverlayController.reminderRecordKey, fill: Self.meetingColor.opacity(0.9), label: "Record this meeting") {
                    controller.recordReminder()
                }
                pillButton("Dismiss", key: UntypeOverlayController.reminderDismissKey, fill: Self.quietFill, label: "Dismiss the reminder") {
                    controller.dismissReminder()
                }
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("\(controller.reminderCaption): \(controller.reminderTitle), \(controller.reminderDetail)")
    }

    /// Naming a meeting by voice: the words appear as they are heard; Done
    /// (Return) uses them, Cancel (Esc) keeps the current name. After that
    /// the card keeps the words while the name is made.
    private var namingView: some View {
        let heard = controller.namingHeard
        let busy = controller.namingWorking
        return tallCard {
            VStack(alignment: .leading, spacing: 2) {
                TimelineView(.animation(minimumInterval: 1.0 / 30.0)) { _ in
                    let now = ProcessInfo.processInfo.systemUptime
                    let count = Int(Self.visibleSeconds * UntypeWaveformBuffer.pointsPerSecond)
                    HStack(spacing: 5) {
                        pulsingDot(busy ? UntypeDesignTokens.accentAmber : Self.traceColor, at: now)
                        if busy {
                            cardCaption(controller.namingCancelling ? "Cancelling…" : "Making the name…", color: Color.white.opacity(0.75))
                        } else {
                            cardCaption("Listening", color: Color.white.opacity(0.75))
                            levelBars(controller.namingTrace(count: count, at: now), color: Self.traceColor, bars: 12)
                                .frame(width: 44, height: 10)
                        }
                    }
                }
                if heard.isEmpty {
                    cardBody(busy ? "…" : "Say the topic and who was there", color: Color.white.opacity(0.55))
                } else {
                    // The newest words stay in view.
                    cardBody(heard, truncation: .head)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            if !busy {
                VStack(spacing: 4) {
                    pillButton(
                        "Done",
                        keySymbol: controller.namingKeysActive ? "return" : nil,
                        key: UntypeOverlayController.namingDoneKey,
                        fill: Self.savedColor.opacity(0.85),
                        label: "Use this name"
                    ) {
                        controller.finishNaming()
                    }
                    pillButton(
                        "Cancel",
                        keyText: controller.namingKeysActive ? "esc" : nil,
                        key: UntypeOverlayController.namingCancelKey,
                        fill: Self.quietFill,
                        label: "Cancel, keep the current name"
                    ) {
                        controller.cancelNaming()
                    }
                }
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(busy ? "Making the meeting's name" : "Listening to the meeting's name")
    }

    /// The tray's dark rounded background; dragging it moves the overlay
    /// (`UntypeOverlayHostingView`).
    private var trayBackground: some View {
        RoundedRectangle(cornerRadius: 14, style: .continuous)
            .fill(Color(white: 0.08).opacity(0.94))
            .overlay(
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .strokeBorder(Color.white.opacity(0.10), lineWidth: 1)
            )
            .padding(1)
            .accessibilityLabel("Drag to move the overlay, double-click to reset its place")
    }

    /// The tray: its row of controls and, under it, two lines that say what
    /// a dictation does now (or what the control under the mouse is).
    private var trayControls: some View {
        VStack(spacing: 0) {
            trayControlRow
            Spacer(minLength: 0)
            if let status = trayStatus {
                VStack(spacing: 1) {
                    Text(status.title)
                        .font(.system(size: 10.5, weight: .semibold, design: .rounded))
                        .foregroundStyle(Color.white)
                    Text(status.detail ?? " ")
                        .font(.system(size: 9.5, weight: .medium, design: .rounded))
                        .foregroundStyle(Color.white.opacity(0.6))
                }
                .lineLimit(1)
                .minimumScaleFactor(0.75)
                .padding(.horizontal, 10)
                .frame(maxWidth: .infinity)
                .accessibilityElement(children: .combine)
            }
        }
        .padding(.top, 7)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
    }

    /// The tray's top row: translation direction on the left, Record and
    /// Settings on the right.
    private var trayControlRow: some View {
        HStack(spacing: 4) {
            Text("Translate")
                .font(.system(size: 9, weight: .semibold, design: .rounded))
                .foregroundStyle(Color.white.opacity(0.6))
                .padding(.trailing, 2)
            ForEach(offeredTranslationChoices, id: \.policy) { choice in
                let selected = controller.translationPolicy == choice.policy.rawValue
                Button {
                    controller.setTranslationPolicy(choice.policy)
                } label: {
                    Text(choice.label)
                        .font(.system(size: 9.5, weight: .bold, design: .rounded))
                        .foregroundStyle(selected ? Color.black.opacity(0.85) : Color.white.opacity(0.8))
                        .frame(width: 24, height: 15)
                        .background(
                            Capsule(style: .continuous)
                                .fill(selected ? Color.white.opacity(0.9) : Color.white.opacity(0.08))
                        )
                }
                .buttonStyle(.plain)
                .contentShape(Capsule(style: .continuous))
                .background(hitFrame(UntypeOverlayController.translationKeyPrefix + choice.policy.rawValue))
                .accessibilityLabel("Translate: \(choice.title)\(selected ? ", selected" : "")")
            }
            Spacer(minLength: 0)
            Button {
                controller.toggleMeeting()
            } label: {
                let hovered = controller.hoveredChip == UntypeOverlayController.meetingKey
                HStack(spacing: 3) {
                    Image(systemName: isMeeting ? "stop.fill" : "circle.fill")
                        .font(.system(size: 7, weight: .bold))
                    Text(isMeeting ? "Stop" : "Record")
                        .font(.system(size: 10, weight: .bold, design: .rounded))
                }
                .foregroundStyle(Color.white)
                .padding(.horizontal, 8)
                .frame(height: 17)
                .background(Capsule(style: .continuous).fill(Self.meetingColor.opacity(hovered ? 1 : 0.85)))
            }
            .buttonStyle(.plain)
            .contentShape(Rectangle())
            .background(hitFrame(UntypeOverlayController.meetingKey))
            .accessibilityLabel(isMeeting ? "Stop meeting recording" : "Record meeting")
            if isMeeting {
                Button {
                    controller.attachClipboard()
                } label: {
                    Image(systemName: "paperclip")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(Color.white.opacity(controller.hoveredChip == UntypeOverlayController.attachKey ? 0.95 : 0.7))
                        .frame(width: 18, height: 15)
                }
                .buttonStyle(.plain)
                .contentShape(Rectangle())
                .background(hitFrame(UntypeOverlayController.attachKey))
                .accessibilityLabel("Attach the clipboard to the meeting")
            }
            Button {
                controller.openTranscriptionWindow()
            } label: {
                Image(systemName: "captions.bubble.fill")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(Color.white.opacity(controller.hoveredChip == UntypeOverlayController.transcriptionKey ? 0.95 : 0.7))
                    .frame(width: 18, height: 15)
            }
            .buttonStyle(.plain)
            .contentShape(Rectangle())
            .background(hitFrame(UntypeOverlayController.transcriptionKey))
            .accessibilityLabel("Open the transcription window")
            Button {
                controller.openSettings()
            } label: {
                Image(systemName: "gearshape.fill")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(Color.white.opacity(controller.hoveredChip == UntypeOverlayController.settingsKey ? 0.95 : 0.7))
                    .frame(width: 18, height: 15)
            }
            .buttonStyle(.plain)
            .contentShape(Rectangle())
            .background(hitFrame(UntypeOverlayController.settingsKey))
            .accessibilityLabel("Open Settings")
        }
        .padding(.horizontal, 12)
    }

    var body: some View {
        VStack(spacing: 6) {
            if controller.overlayPhase == "naming" {
                namingView
            } else if controller.overlayPhase == "reminder" {
                reminderCard
            } else if let notice = controller.notice, controller.noticeAction != nil {
                savedCard(notice)
            } else if let notice = controller.notice {
                Text(notice)
                    .font(.system(size: 11, weight: .semibold, design: .rounded))
                    .foregroundStyle(Color.white)
                    .multilineTextAlignment(.center)
                    .lineLimit(2)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
                    .background(Capsule(style: .continuous).fill(Color.black.opacity(0.7)))
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if showsTray {
                trayControls
                    .transition(.opacity)
            } else if isIdle && isMeeting {
                meetingCard
            } else if isIdle {
                // Nothing is being recorded or processed: no trace. The tray's
                // row is laid out invisibly so the Record spot opens the tray.
                trayControls
                    .opacity(0)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
            } else {
                TimelineView(.animation(minimumInterval: 1.0 / 60.0)) { _ in
                    let count = Int(Self.visibleSeconds * UntypeWaveformBuffer.pointsPerSecond)
                    let trace = controller.oscilloscopeTrace(count: count, at: ProcessInfo.processInfo.systemUptime)
                    Canvas { canvas, size in
                        drawTrace(trace, in: &canvas, size: size, color: Self.traceColor.opacity(isRecording ? 1 : 0.7))
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .accessibilityHidden(true)
                .overlay(alignment: .top) {
                    if isRecording, let hint = controller.handsFreeHint {
                        Text(hint)
                            .font(.system(size: 9.5, weight: .semibold, design: .rounded))
                            .foregroundStyle(Color.white)
                            .lineLimit(1)
                            .padding(.horizontal, 7)
                            .padding(.vertical, 2)
                            .background(Capsule(style: .continuous).fill(Color.black.opacity(0.7)))
                            .accessibilityLabel(hint)
                    }
                }
            }

            HStack(spacing: 6) {
                ForEach(shownOperators, id: \.label) { item in
                    Button {
                        controller.toggleOperator(letter: item.label)
                    } label: {
                        operatorChip(item.label, name: item.name, enabled: item.enabled)
                    }
                    .buttonStyle(.plain)
                    .contentShape(Capsule(style: .continuous))
                    .background(hitFrame(item.label))
                    .overlay(alignment: .topTrailing) {
                        if showsTray, controller.hoveredChip == item.label
                            || controller.hoveredChip == UntypeOverlayController.pinKeyPrefix + item.label {
                            pinBadge(item.label)
                        }
                    }
                }
            }
            .opacity(chipOpacity)
            .animation(.easeOut(duration: 0.15), value: chipsCollapsed)
        }
        .padding(.top, 2)
        .padding(.bottom, 5)
        .frame(width: controller.overlaySize.width, height: controller.overlaySize.height)
        .background {
            if showsTray {
                trayBackground
                    .transition(.opacity)
            }
        }
        .accessibilityElement(children: .contain)
        .overlay(alignment: .topLeading) {
            // The open tray explains the control under the mouse in its
            // own two lines, so nothing floats over it.
            if !showsTray, let tooltip, let anchor = controller.hoveredChip.flatMap({ frames[$0] }) {
                VStack(spacing: 1) {
                    Text(tooltip.title)
                        .font(.system(size: 10, weight: .semibold, design: .rounded))
                    if let detail = tooltip.detail {
                        Text(detail)
                            .font(.system(size: 9.5, weight: .regular, design: .rounded))
                            .foregroundStyle(Color.white.opacity(0.85))
                    }
                }
                    .foregroundStyle(Color.white)
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .background(RoundedRectangle(cornerRadius: 7, style: .continuous).fill(Color.black.opacity(0.75)))
                    // Placed by its own measured size (alignment guides see it).
                    .alignmentGuide(.leading) { -tooltipX(width: $0.width, over: anchor) }
                    .alignmentGuide(.top) { -tooltipY(height: $0.height, over: anchor) }
                    .frame(
                        width: controller.overlaySize.width,
                        height: controller.overlaySize.height,
                        alignment: .topLeading
                    )
                    .allowsHitTesting(false)
            }
        }
        .animation(.easeOut(duration: 0.15), value: controller.trayOpen)
        .coordinateSpace(name: Self.coordinateSpace)
        .onPreferenceChange(UntypeOverlayChipFrames.self) { value in
            controller.chipFrames = value
            frames = value
        }
        .accessibilityLabel(isIdle ? "untype operators" : isRecording ? "Push to talk, listening" : "Push to talk, processing")
    }

    /// On: solid amber with a dark letter. Off: dark with a white letter and
    /// a light outline, readable on light and dark windows alike. Both carry a
    /// shadow so they stay readable over any window behind the panel.
    private func operatorChip(_ letter: String, name: String, enabled: Bool) -> some View {
        Text(letter)
            .font(.system(size: 10, weight: .heavy, design: .rounded))
            .foregroundStyle(enabled ? Color.black.opacity(0.85) : Color.white.opacity(0.95))
            .frame(width: 20, height: 16)
            .background(
                Capsule(style: .continuous)
                    .fill(enabled ? UntypeDesignTokens.accentAmber : Color(white: 0.12).opacity(0.72))
            )
            .overlay(
                Capsule(style: .continuous)
                    .strokeBorder(enabled ? Color.clear : Color.white.opacity(0.45), lineWidth: 1)
            )
            .overlay(
                Capsule(style: .continuous)
                    .strokeBorder(Color.white.opacity(controller.hoveredChip == letter ? 0.95 : 0), lineWidth: 1.5)
            )
            .shadow(color: .black.opacity(0.3), radius: 1.5, y: 0.5)
            .accessibilityLabel("\(name) \(enabled ? "on" : "off")")
    }

    /// A thin line through every point; a faint shadow keeps it readable on
    /// both light and dark windows behind the transparent panel.
    private func drawTrace(_ trace: [Float], in canvas: inout GraphicsContext, size: CGSize, color: Color) {
        guard trace.count > 1 else {
            return
        }
        let midY = size.height / 2
        let halfHeight = size.height / 2 - 2
        let step = size.width / CGFloat(trace.count - 1)
        var path = Path()
        for (index, value) in trace.enumerated() {
            let point = CGPoint(x: CGFloat(index) * step, y: midY - CGFloat(value) * halfHeight)
            if index == 0 {
                path.move(to: point)
            } else {
                path.addLine(to: point)
            }
        }
        canvas.addFilter(.shadow(color: .black.opacity(0.35), radius: 1.5))
        canvas.stroke(
            path,
            with: .color(color),
            style: StrokeStyle(lineWidth: 1.2, lineCap: .round, lineJoin: .round)
        )
    }
}

// MARK: - Onboarding sheet

@MainActor
struct UntypeCredentialsEditorView: View {
    @ObservedObject var model: UntypeUIModel
    var onDismiss: () -> Void
    @State private var values: [String: String] = [:]
    @State private var original: [String: String] = [:]
    @State private var errorMessage: String?
    @State private var revealSecrets = false

    private struct Field {
        let key: String
        let label: String
        let secret: Bool
        let hint: String
    }

    private static let speechFields: [Field] = [
        Field(key: "SONIOX_API_KEY", label: "Soniox API key", secret: true, hint: "Required when the provider is Soniox (default)."),
        Field(key: "ELEVENLABS_API_KEY", label: "ElevenLabs API key", secret: true, hint: "Required when the provider is ElevenLabs."),
        Field(key: "GOOGLE_API_KEY", label: "Google Gemini API key", secret: true, hint: "Required when the provider is Google; also used for refinement with the google LLM provider.")
    ]

    private static let llmFields: [Field] = [
        Field(key: "AZURE_OPENAI_API_KEY", label: "Azure OpenAI API key", secret: true, hint: "Required for refinement with the azure-openai provider."),
        Field(key: "AZURE_OPENAI_ENDPOINT", label: "Azure OpenAI endpoint", secret: false, hint: "https://<resource>.openai.azure.com"),
        Field(key: "AZURE_OPENAI_DEPLOYMENT", label: "Azure OpenAI deployment", secret: false, hint: "Deployment name, e.g. gpt-5.4"),
        Field(key: "AZURE_OPENAI_API_VERSION", label: "Azure OpenAI API version", secret: false, hint: "Leave empty to use the built-in default."),
        Field(key: "ANTHROPIC_FOUNDRY_API_KEY", label: "Claude on Azure Foundry key", secret: true, hint: "Foundry resource key; required with the azure-anthropic provider."),
        Field(key: "ANTHROPIC_FOUNDRY_RESOURCE", label: "Foundry resource name", secret: false, hint: "e.g. my-resource (https://my-resource.services.ai.azure.com)"),
        Field(key: "ANTHROPIC_API_KEY", label: "Anthropic API key", secret: true, hint: "Required with the anthropic provider (api.anthropic.com)."),
        Field(key: "DEEPSEEK_API_KEY", label: "DeepSeek API key", secret: true, hint: "Required with the deepseek provider (api.deepseek.com).")
    ]

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            HStack(alignment: .top, spacing: 12) {
                Image(systemName: "key.fill")
                    .font(.system(size: 20, weight: .semibold))
                    .foregroundStyle(UntypeDesignTokens.accentAmber)
                    .frame(width: 36, height: 36)
                    .background(UntypeDesignTokens.accentAmber.opacity(0.14), in: RoundedRectangle(cornerRadius: 9, style: .continuous))
                VStack(alignment: .leading, spacing: 4) {
                    Text("Provider credentials")
                        .font(.system(size: 18, weight: .semibold))
                    Text("Saved to ~/.tool-agents/untype/.env (readable only by you). Empty fields leave the key unset.")
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Toggle("Show", isOn: $revealSecrets)
                    .toggleStyle(.switch)
                    .controlSize(.small)
                    .help("Reveal secret values while editing")
            }

            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    section("Speech-to-text (at least one)", fields: Self.speechFields)
                    section("LLM refinement and translation (optional)", fields: Self.llmFields)
                }
                .padding(.trailing, 4)
            }

            if let errorMessage {
                Text(errorMessage)
                    .font(.system(size: 12))
                    .foregroundStyle(UntypeStatusTone.warn.color)
                    .fixedSize(horizontal: false, vertical: true)
            }

            HStack(spacing: 10) {
                Text(changedSummary)
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
                Spacer()
                Button("Cancel") { onDismiss() }
                    .keyboardShortcut(.cancelAction)
                Button("Save") { save() }
                    .buttonStyle(.borderedProminent)
                    .tint(UntypeDesignTokens.accentAmber)
                    .keyboardShortcut(.defaultAction)
                    .disabled(!hasChanges)
            }
        }
        .padding(28)
        .frame(width: 620, height: 560)
        .background(.regularMaterial)
        .onAppear(perform: load)
    }

    private func section(_ title: String, fields: [Field]) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            UntypeSectionHeader(title)
            ForEach(fields, id: \.key) { field in
                VStack(alignment: .leading, spacing: 4) {
                    HStack(spacing: 8) {
                        Text(field.label)
                            .font(.system(size: 12, weight: .semibold))
                        Text(field.key)
                            .font(.system(size: 10, design: .monospaced))
                            .foregroundStyle(.secondary)
                        Spacer()
                        if !(original[field.key] ?? "").isEmpty {
                            Text("set")
                                .font(.system(size: 10, weight: .bold, design: .monospaced))
                                .foregroundStyle(UntypeStatusTone.ok.color)
                                .textCase(.uppercase)
                        }
                    }
                    Group {
                        if field.secret && !revealSecrets {
                            SecureField(field.hint, text: binding(for: field.key))
                        } else {
                            TextField(field.hint, text: binding(for: field.key))
                        }
                    }
                    .textFieldStyle(.roundedBorder)
                    .font(.system(size: 12, design: .monospaced))
                    .autocorrectionDisabled()
                }
            }
        }
    }

    private func binding(for key: String) -> Binding<String> {
        Binding(
            get: { values[key] ?? "" },
            set: { values[key] = $0 }
        )
    }

    private var hasChanges: Bool {
        Self.allKeys.contains { (values[$0] ?? "") != (original[$0] ?? "") }
    }

    private var changedSummary: String {
        let changed = Self.allKeys.filter { (values[$0] ?? "") != (original[$0] ?? "") }
        if changed.isEmpty { return "No changes" }
        return "\(changed.count) change\(changed.count == 1 ? "" : "s") pending"
    }

    private static var allKeys: [String] {
        (speechFields + llmFields).map(\.key)
    }

    private func load() {
        let current = model.loadCredentialValues()
        original = current
        values = current
    }

    private func save() {
        var changes: [String: String] = [:]
        for key in Self.allKeys where (values[key] ?? "") != (original[key] ?? "") {
            changes[key] = values[key] ?? ""
        }
        guard !changes.isEmpty else {
            onDismiss()
            return
        }
        do {
            try model.saveCredentials(changes)
            onDismiss()
        } catch {
            errorMessage = error.localizedDescription
        }
    }
}

@MainActor
struct UntypeOnboardingView: View {
    @ObservedObject var model: UntypeUIModel
    var onDismiss: () -> Void
    @State private var showCredentials = false
    @State private var showPermissionGuide = false

    private static let microphoneSettingsURL = UntypeSettingsDeepLink.url(for: .microphone)
    private static let accessibilitySettingsURL = UntypeSettingsDeepLink.url(for: .accessibility)
    private static let inputMonitoringSettingsURL = UntypeSettingsDeepLink.url(for: .inputMonitoring)

    var body: some View {
        VStack(spacing: 0) {
            ScrollView {
                VStack(spacing: 22) {
                    onboardingContent
                }
                .padding(.bottom, 8)
            }
            footer
        }
        .padding(32)
        .frame(width: 760, height: 640)
        .background(.regularMaterial)
        .sheet(isPresented: $showCredentials) {
            UntypeCredentialsEditorView(model: model) {
                showCredentials = false
            }
        }
        .onAppear {
            showPermissionGuide = needsMic || needsAccessibility
        }
        .accessibilityElement(children: .contain)
    }

    @ViewBuilder
    private var onboardingContent: some View {
            HStack(alignment: .top, spacing: 14) {
                UntypeBrandMark(size: 52)
                VStack(alignment: .leading, spacing: 6) {
                    Text("WELCOME")
                        .font(.system(size: 11, weight: .bold, design: .monospaced))
                        .foregroundStyle(UntypeDesignTokens.accentAmber)
                        .tracking(1.2)
                    Text("Hold a key. Speak.\nType with your voice.")
                        .font(.system(size: 26, weight: .semibold))
                        .foregroundStyle(.primary)
                        .fixedSize(horizontal: false, vertical: true)
                    Text("untype is a Swift-native dictation companion for macOS. Push-to-talk in any app, with optional LLM refinement, translation, and clipboard or focused-input delivery.")
                        .font(.system(size: 13))
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: 520, alignment: .leading)
                }
                Spacer()
            }

            HStack(spacing: 12) {
                onboardingStep(
                    number: 1,
                    title: "Microphone access",
                    body: "Required for AVAudioEngine to capture input.",
                    tone: UntypeStatusToneMap.microphone(model.settings.microphoneStatus),
                    actionLabel: needsMic ? "Grant" : nil,
                    deepLink: UntypeSettingsDeepLink.url(for: .microphone)
                )
                onboardingStep(
                    number: 2,
                    title: UntypeSettingsDeepLink.accessibilityCardTitle,
                    body: "Lets untype listen for the push-to-talk hotkey and insert text into the focused field.",
                    tone: UntypeStatusToneMap.accessibility(model.settings.accessibilityStatus),
                    actionLabel: needsAccessibility ? "Grant" : nil,
                    deepLink: UntypeSettingsDeepLink.url(for: .accessibility)
                )
                onboardingStep(
                    number: 3,
                    title: "Provider credentials",
                    body: "At least one STT key (Soniox, ElevenLabs or Google) and an LLM key if you want refinement.",
                    tone: UntypeStatusToneMap.credential(model.settings.apiKeyStatus),
                    actionLabel: needsCredential ? "Set keys…" : nil,
                    deepLink: nil,
                    action: { showCredentials = true }
                )
            }

            permissionGuide

            HStack(alignment: .top, spacing: 18) {
                VStack(alignment: .leading, spacing: 8) {
                    UntypeSectionHeader("Push-to-talk hotkey")
                    HStack(spacing: 8) {
                        ForEach(hotkeyTokens, id: \.self) { token in
                            UntypeKbd(token)
                                .scaleEffect(1.15, anchor: .leading)
                                .padding(.trailing, 4)
                        }
                        Button("Change…") {
                            model.showSettingsWindow?("push-to-talk")
                        }
                        .buttonStyle(.borderless)
                    }
                    Text("Hold to record, release to submit; or tap, then Enter sends, the hotkey types only, Esc discards. Auto-warms a new provider session after each turn.")
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .frame(maxWidth: .infinity, alignment: .leading)

                Divider().frame(maxHeight: 88)

                VStack(alignment: .leading, spacing: 8) {
                    UntypeSectionHeader("Config search path")
                    VStack(alignment: .leading, spacing: 2) {
                        Text("CLI flag").foregroundStyle(.secondary)
                        Text("./.env").foregroundStyle(.secondary)
                        Text("~/.tool-agents/untype/.env").foregroundStyle(UntypeDesignTokens.accentAmber)
                        Text("shell environment").foregroundStyle(.secondary)
                    }
                    .font(.system(size: 11.5, design: .monospaced))
                    .padding(10)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(Color.primary.opacity(0.04), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .padding(16)
            .background(.thinMaterial, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .strokeBorder(Color.primary.opacity(0.06))
            )
    }

    private var footer: some View {
            HStack(spacing: 10) {
                Text(footerSummary)
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
                Spacer()
                Button("Skip for now") {
                    Self.markSkipped()
                    onDismiss()
                }
                Button(primaryActionTitle) {
                    if let url = primaryActionURL {
                        NSWorkspace.shared.open(url)
                    } else if needsCredential {
                        showCredentials = true
                    } else {
                        onDismiss()
                    }
                }
                .buttonStyle(.borderedProminent)
                .tint(UntypeDesignTokens.accentAmber)
            }
            .padding(.top, 14)
    }

    // MARK: Permission guide

    private var permissionGuide: some View {
        DisclosureGroup(isExpanded: $showPermissionGuide) {
            VStack(alignment: .leading, spacing: 14) {
                Text("macOS grants these per app. After changing any of them, quit untype and open it again. Each pane lists untype only after it has been added there once.")
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)

                permissionGuideBlock(
                    title: "Microphone",
                    status: model.settings.microphoneStatus,
                    tone: UntypeStatusToneMap.microphone(model.settings.microphoneStatus),
                    steps: [
                        "Click Start Listening (or hold the hotkey) once. macOS asks \"untype would like to access the microphone\": click Allow.",
                        "If there was no prompt, or you clicked Don't Allow earlier: System Settings › Privacy & Security › Microphone, switch untype on. untype appears in that list only after it has asked once, so do the first step first."
                    ],
                    settingsURL: Self.microphoneSettingsURL,
                    settingsLabel: "Open Microphone settings"
                )

                permissionGuideBlock(
                    title: "\(UntypeSettingsDeepLink.accessibilityPaneName) (push-to-talk hotkey and text insertion)",
                    status: model.settings.accessibilityStatus,
                    tone: UntypeStatusToneMap.accessibility(model.settings.accessibilityStatus),
                    steps: [
                        "\(UntypeSettingsDeepLink.accessibilityPanePath).",
                        "Click the + button below the list, pick Applications › untype, click Open, then make sure the switch next to untype is on. macOS may ask for your password or Touch ID.",
                        "Quit untype and open it again.",
                        "If the switch is already on but untype still reports \"not trusted\" (typical after an update changed the app's signature): select untype in the list, click −, add it again with +, then quit and reopen untype."
                    ],
                    settingsURL: Self.accessibilitySettingsURL,
                    settingsLabel: "Open \(UntypeSettingsDeepLink.accessibilityPaneName) settings"
                )

                permissionGuideBlock(
                    title: "Input Monitoring (only if the hotkey does not fire while another app is in front)",
                    status: nil,
                    tone: nil,
                    steps: [
                        "System Settings › Privacy & Security › Input Monitoring.",
                        "Click +, pick Applications › untype, click Open, switch it on. If an older untype entry is already there, remove it with − first.",
                        "Quit untype and open it again."
                    ],
                    settingsURL: Self.inputMonitoringSettingsURL,
                    settingsLabel: "Open Input Monitoring settings"
                )

                HStack(spacing: 8) {
                    Button {
                        model.refreshCredentials()
                    } label: {
                        Label("Re-check status", systemImage: "arrow.clockwise")
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    Text("Status is read live from macOS; if it still disagrees with what untype reports during dictation, use the remove-and-add-again step above.")
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .padding(.top, 10)
        } label: {
            HStack(spacing: 8) {
                Image(systemName: "lock.shield")
                    .foregroundStyle(UntypeDesignTokens.accentAmber)
                Text("How to enable Microphone, \(UntypeSettingsDeepLink.accessibilityPaneName) and Input Monitoring")
                    .font(.system(size: 13, weight: .semibold))
                Spacer()
                if needsMic || needsAccessibility {
                    Text("action needed")
                        .font(.system(size: 10, weight: .bold, design: .monospaced))
                        .foregroundStyle(UntypeStatusTone.warn.color)
                        .textCase(.uppercase)
                        .tracking(0.4)
                }
            }
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.thinMaterial, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .strokeBorder(Color.primary.opacity(0.06))
        )
    }

    private func permissionGuideBlock(
        title: String,
        status: String?,
        tone: UntypeStatusTone?,
        steps: [String],
        settingsURL: String,
        settingsLabel: String
    ) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Text(title)
                    .font(.system(size: 12, weight: .semibold))
                if let status, let tone {
                    UntypeStatusDot(tone: tone, size: 6)
                    Text(status)
                        .font(.system(size: 10.5, design: .monospaced))
                        .foregroundStyle(tone.color)
                }
                Spacer()
                Button(settingsLabel) {
                    if let url = URL(string: settingsURL) {
                        NSWorkspace.shared.open(url)
                    }
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
            }
            ForEach(Array(steps.enumerated()), id: \.offset) { index, step in
                HStack(alignment: .top, spacing: 8) {
                    Text("\(index + 1).")
                        .font(.system(size: 11.5, weight: .semibold, design: .monospaced))
                        .foregroundStyle(.secondary)
                        .frame(width: 18, alignment: .trailing)
                    Text(step)
                        .font(.system(size: 11.5))
                        .foregroundStyle(.primary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
    }

    private var hotkeyTokens: [String] {
        let separator: Character = model.settings.hotkey.contains("+") ? "+" : "-"
        return model.settings.hotkey.split(separator: separator).map { String($0) }
    }

    private var needsMic: Bool {
        UntypeStatusToneMap.microphone(model.settings.microphoneStatus) != .ok
    }

    private var needsAccessibility: Bool {
        UntypeStatusToneMap.accessibility(model.settings.accessibilityStatus) != .ok
    }

    private var needsCredential: Bool {
        UntypeStatusToneMap.credential(model.settings.apiKeyStatus) != .ok
    }

    private var readyCount: Int {
        [!needsMic, !needsAccessibility, !needsCredential].filter { $0 }.count
    }

    private var footerSummary: String {
        "\(readyCount) of 3 ready · macOS 14+ · Swift 6 · untype"
    }

    private var primaryActionTitle: String {
        if needsAccessibility { return "Grant \(UntypeSettingsDeepLink.accessibilityPaneName)" }
        if needsMic { return "Grant Microphone" }
        if needsCredential { return "Set keys" }
        return "Get started"
    }

    private var primaryActionURL: URL? {
        if needsAccessibility { return URL(string: UntypeSettingsDeepLink.url(for: .accessibility)) }
        if needsMic { return URL(string: UntypeSettingsDeepLink.url(for: .microphone)) }
        return nil
    }

    private func onboardingStep(
        number: Int,
        title: String,
        body: String,
        tone: UntypeStatusTone,
        actionLabel: String?,
        deepLink: String?,
        action: (() -> Void)? = nil
    ) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .center) {
                Text("\(number)")
                    .font(.system(size: 12, weight: .bold, design: .monospaced))
                    .foregroundStyle(UntypeDesignTokens.accentAmber)
                    .frame(width: 22, height: 22)
                    .background(UntypeDesignTokens.accentAmber.opacity(0.14), in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                Spacer()
                HStack(spacing: 5) {
                    UntypeStatusDot(tone: tone, size: 6)
                    Text(tone == .ok ? "ready" : tone == .warn ? "action" : "set up")
                        .font(.system(size: 10, weight: .bold, design: .monospaced))
                        .foregroundStyle(tone.color)
                        .textCase(.uppercase)
                        .tracking(0.4)
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 3)
                .background(tone.color.opacity(0.14), in: Capsule(style: .continuous))
            }
            Text(title)
                .font(.system(size: 15, weight: .semibold))
            Text(body)
                .font(.system(size: 12))
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            if let actionLabel {
                Button(actionLabel) {
                    if let action {
                        action()
                    } else if let link = deepLink, let url = URL(string: link) {
                        NSWorkspace.shared.open(url)
                    } else {
                        model.refreshCredentials()
                    }
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
            }
            Spacer(minLength: 0)
        }
        .padding(14)
        .frame(maxWidth: .infinity, minHeight: 168, alignment: .topLeading)
        .background(.thinMaterial, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .strokeBorder(Color.primary.opacity(0.06))
        )
    }

    // Onboarding skip persistence — non-secret, 24h re-prompt suppression.
    private static let skipKey = "untype.onboardingSkippedAt"

    static func markSkipped() {
        UserDefaults.standard.set(Date().timeIntervalSince1970, forKey: skipKey)
    }

    static func recentlySkipped() -> Bool {
        let skippedAt = UserDefaults.standard.double(forKey: skipKey)
        guard skippedAt > 0 else { return false }
        return (Date().timeIntervalSince1970 - skippedAt) < 24 * 60 * 60
    }
}

// MARK: - Compact mini window view

@MainActor
private struct UntypeMiniView: View {
    @ObservedObject var model: UntypeUIModel

    private var isRecording: Bool { model.isRunning }
    private var liveText: String { model.timeline.partial?.text ?? "" }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 10) {
                UntypeBrandMark(size: 32)
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 6) {
                        UntypeStatusDot(tone: isRecording ? .recording : .accent, size: 6)
                        Text(isRecording ? "RECORDING" : "WARM")
                            .font(.system(size: 10, weight: .bold, design: .monospaced))
                            .foregroundStyle(isRecording ? UntypeDesignTokens.recordingRed : UntypeDesignTokens.accentAmber)
                            .tracking(0.7)
                        Text("· \(model.settings.provider)")
                            .font(.system(size: 10.5, design: .monospaced))
                            .foregroundStyle(.secondary)
                    }
                    Text(model.sessionState)
                        .font(.system(size: 14, weight: .semibold))
                }
                Spacer()
                UntypeRecordButton(
                    isRecording: model.isRunning,
                    titleIdle: "Listen",
                    titleRecording: "Stop"
                ) {
                    model.isRunning ? model.stopPrimarySession() : model.startManualSession()
                }
            }

            VStack(alignment: .leading, spacing: 4) {
                Text(isRecording ? "LIVE · PARTIAL" : "IDLE")
                    .font(.system(size: 9.5, weight: .bold, design: .monospaced))
                    .foregroundStyle(isRecording ? UntypeDesignTokens.recordingRed : .secondary)
                    .tracking(0.7)
                Text(liveText.isEmpty ? "press \(model.settings.hotkey)" : liveText)
                    .font(.system(size: 13))
                    .italic(liveText.isEmpty)
                    .foregroundStyle(liveText.isEmpty ? Color.secondary : Color.primary)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .padding(10)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(.thinMaterial, in: RoundedRectangle(cornerRadius: 10, style: .continuous))

            HStack(spacing: 6) {
                UntypeOperatorChip(letter: "R", label: "Refine", isOn: model.settings.refine, isRecording: isRecording, isCompact: true) {
                    model.toggleOperator(.refine)
                }
                UntypeOperatorChip(letter: "T", label: "Translate", isOn: model.settings.translate, isRecording: isRecording, isCompact: true) {
                    model.toggleOperator(.translate)
                }
                UntypeOperatorChip(letter: "A", label: "Ask", isOn: model.settings.ask, isRecording: isRecording, isCompact: true) {
                    model.toggleOperator(.ask)
                }
                if model.settings.experimentalOperators {
                    UntypeOperatorChip(letter: "F", label: "Follow-up", isOn: model.settings.followup, isRecording: isRecording, isCompact: true) {
                        model.toggleOperator(.followup)
                    }
                }
                if model.settings.experimentalOperators {
                    UntypeOperatorChip(letter: "S", label: "Selection", isOn: model.settings.selection, isRecording: isRecording, isCompact: true) {
                        model.toggleOperator(.selection)
                    }
                }
                UntypeOperatorChip(letter: "L", label: "Alt LLM", isOn: model.settings.alternative, isRecording: isRecording, isCompact: true) {
                    model.toggleOperator(.alternative)
                }
                if model.settings.experimentalOperators {
                    UntypeOperatorChip(letter: "W", label: "Screenshot", isOn: model.settings.screenshot, isRecording: isRecording, isCompact: true) {
                        model.toggleOperator(.screenshot)
                    }
                }
                if model.settings.experimentalOperators {
                    UntypeOperatorChip(letter: "X", label: "Window text", isOn: model.settings.windowText, isRecording: isRecording, isCompact: true) {
                        model.toggleOperator(.windowText)
                    }
                }
                UntypeOperatorChip(letter: "C", label: "Clipboard", isOn: model.settings.clipboard, isRecording: isRecording, isCompact: true) {
                    model.toggleOperator(.clipboard)
                }
                UntypeOperatorChip(letter: "I", label: "Input", isOn: model.settings.focusedInput, isRecording: isRecording, isCompact: true) {
                    model.toggleOperator(.input)
                }
                Spacer()
                UntypeWaveformView(isActive: isRecording, barCount: 18, height: 20)
                Text(isRecording ? "live" : "silent")
                    .font(.system(size: 10, weight: .semibold, design: .monospaced))
                    .foregroundStyle(isRecording ? UntypeDesignTokens.recordingRed : .secondary)
            }
        }
        .padding(14)
        .frame(minWidth: 440, minHeight: 220)
        .background(.regularMaterial)
    }
}

@MainActor
private final class UntypeHotkeyMonitor {
    private weak var model: UntypeUIModel?
    private var localMonitor: Any?
    private var globalMonitor: Any?
    private var descriptor: UntypeHotkeyDescriptor?
    /// The selection hotkey (no press/release state: one action per press).
    private var selectionDescriptor: UntypeHotkeyDescriptor?
    private var eventTap: UntypeQuartzHotkeyEventTap?
    private var carbonMonitor: UntypeCarbonHotkeyMonitor?
    private let state = UntypeHotkeySharedState()

    init(model: UntypeUIModel) {
        self.model = model
    }

    func configure(settings: UntypeUISettings) {
        stop()
        guard settings.hotkeyEnabled else {
            model?.hotkeyMonitorStatus = "disabled"
            return
        }
        do {
            let descriptor = try UntypeHotkeyDescriptor(settings.hotkey)
            self.descriptor = descriptor
            let selectionDescriptor = settings.selectionHotkeyEnabled
                ? try UntypeHotkeyDescriptor(settings.selectionHotkey)
                : nil
            self.selectionDescriptor = selectionDescriptor
            state.reset()
            if !AXIsProcessTrusted() {
                model?.events.append("diagnostic.warning: Accessibility/Input Monitoring may be required for global hotkey release detection.")
            }
            let carbonMonitor = UntypeCarbonHotkeyMonitor(
                descriptor: descriptor,
                state: state,
                emit: { [weak self] event in
                    dispatchToUI { [weak self] in
                        self?.dispatch(event)
                    }
                }
            )
            let carbonStarted = carbonMonitor.start()
            if carbonStarted {
                self.carbonMonitor = carbonMonitor
            } else {
                model?.events.append("diagnostic.warning: Carbon global hotkey registration could not start. Background push-to-talk depends on the Quartz event tap or AppKit fallback monitors.")
            }
            let tap = UntypeQuartzHotkeyEventTap(
                descriptor: descriptor,
                selectionDescriptor: selectionDescriptor,
                state: state,
                emit: { [weak self] event in
                    dispatchToUI { [weak self] in
                        self?.dispatch(event)
                    }
                }
            )
            if tap.start() {
                eventTap = tap
                state.setReleaseHookAvailable(true)
                model?.hotkeyMonitorStatus = carbonStarted ? "global event tap + carbon hotkey ready" : "global event tap ready"
            } else {
                state.setReleaseHookAvailable(carbonStarted)
                model?.hotkeyMonitorStatus = carbonStarted ? "carbon global hotkey ready; event tap unavailable" : "fallback monitor active; press again if release is blocked"
                model?.events.append("diagnostic.warning: Quartz hotkey event tap could not start. \(carbonStarted ? "Using Carbon global hotkey press/release fallback." : "Falling back to NSEvent monitoring and press-to-toggle behavior if release is not detected.")")
                globalMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.keyDown, .keyUp, .flagsChanged]) { [weak self] event in
                    _ = self?.handle(event: event, source: "global-monitor", suppress: false)
                }
            }
            localMonitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .keyUp, .flagsChanged]) { [weak self] event in
                guard let self else {
                    return event
                }
                return self.handle(event: event, source: "local-monitor", suppress: true) ? nil : event
            }
            model?.appendEvent("diagnostic.info: [untype] hotkey monitor: \(model?.hotkeyMonitorStatus ?? "unknown") (\(settings.hotkey))")
        } catch {
            model?.hotkeyMonitorStatus = "invalid hotkey"
            model?.events.append("diagnostic.warning: \(error.localizedDescription)")
        }
    }

    func stop() {
        eventTap?.stop()
        carbonMonitor?.stop()
        if let localMonitor {
            NSEvent.removeMonitor(localMonitor)
        }
        if let globalMonitor {
            NSEvent.removeMonitor(globalMonitor)
        }
        eventTap = nil
        carbonMonitor = nil
        localMonitor = nil
        globalMonitor = nil
        selectionDescriptor = nil
        state.reset()
    }

    private func handle(event: NSEvent, source: String, suppress: Bool) -> Bool {
        guard let descriptor else {
            return false
        }
        // untype's own live-typing keystrokes: never a hotkey press, release
        // or operator toggle.
        if let cgEvent = event.cgEvent, isUntypeSyntheticKeyboardEvent(cgEvent) {
            return false
        }
        if event.type == .keyDown, !event.isARepeat, descriptor.matches(event) {
            dispatch(.trace("\(source) down"))
        } else if event.type == .keyUp || event.type == .flagsChanged, descriptor.releases(event) {
            dispatch(.trace("\(source) \(event.type == .keyUp ? "up" : "flags")"))
        }
        if event.type == .keyDown {
            if event.isARepeat, descriptor.matches(event) {
                return true
            }
            if state.isPressed(), let key = descriptor.eventKey(event), let operatorKey = OperatorKey.hotkeyKey(key) {
                dispatch(.toggleOperator(operatorKey, source: source))
                return true
            }
            if descriptor.matches(event) {
                if state.releaseHookAvailable() {
                    if state.markPressed() {
                        dispatch(.press(source: source))
                    }
                } else if state.togglePressed() {
                    dispatch(.press(source: source))
                } else {
                    dispatch(.release(source: source))
                }
                return true
            }
            if !state.isPressed(), let selectionDescriptor, selectionDescriptor.matches(event) {
                if !event.isARepeat {
                    dispatch(.selectionHotkey(source: source))
                }
                return true
            }
            return false
        }
        if event.type == .keyUp || event.type == .flagsChanged {
            if state.isPressed(), descriptor.releases(event), state.markReleased() {
                dispatch(.release(source: source))
                return event.type == .keyUp
            }
            return false
        }
        return false
    }

    private func dispatch(_ event: UntypeHotkeyEvent) {
        dispatchToUI { [weak model] in
            guard let model else {
                return
            }
            switch event {
            case .press(let source):
                model.handleHotkeyPress(source: source)
            case .release(let source):
                model.handleHotkeyRelease(source: source)
            case .toggleOperator(let key, let source):
                model.appendEvent("diagnostic.info: [untype] protocol operator hotkey \(key.rawValue) (\(source))")
                model.toggleOperator(key)
            case .selectionHotkey(let source):
                model.handleSelectionHotkey(source: source)
            case .warning(let message):
                model.hotkeyMonitorStatus = "event tap warning"
                model.events.append("diagnostic.warning: \(message)")
            case .trace(let message):
                model.appendEvent("diagnostic.info: [untype] hotkey raw: \(message)")
            }
        }
    }
}

private final class UntypeCarbonHotkeyMonitor {
    private let descriptor: UntypeHotkeyDescriptor
    private let state: UntypeHotkeySharedState
    private let emit: @Sendable (UntypeHotkeyEvent) -> Void
    private var hotkeyRefs: [EventHotKeyRef] = []
    private var handlerRef: EventHandlerRef?
    private let signature = OSType(0x554E5450) // UNTP

    init(
        descriptor: UntypeHotkeyDescriptor,
        state: UntypeHotkeySharedState,
        emit: @escaping @Sendable (UntypeHotkeyEvent) -> Void
    ) {
        self.descriptor = descriptor
        self.state = state
        self.emit = emit
    }

    func start() -> Bool {
        guard let keyCode = descriptor.carbonKeyCode else {
            return false
        }
        var eventTypes = [
            EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed)),
            EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyReleased))
        ]
        let handlerStatus = InstallEventHandler(
            GetApplicationEventTarget(),
            untypeCarbonHotkeyEventHandler,
            eventTypes.count,
            &eventTypes,
            Unmanaged.passUnretained(self).toOpaque(),
            &handlerRef
        )
        guard handlerStatus == noErr else {
            return false
        }
        for (index, modifiers) in descriptor.carbonModifierCombinations.enumerated() {
            var hotkeyRef: EventHotKeyRef?
            let hotkeyID = EventHotKeyID(
                signature: signature,
                id: UInt32(index + 1)
            )
            let status = RegisterEventHotKey(
                UInt32(keyCode),
                modifiers,
                hotkeyID,
                GetApplicationEventTarget(),
                0,
                &hotkeyRef
            )
            if status == noErr, let hotkeyRef {
                hotkeyRefs.append(hotkeyRef)
            }
        }
        if hotkeyRefs.isEmpty {
            stop()
            return false
        }
        return true
    }

    func stop() {
        for hotkeyRef in hotkeyRefs {
            UnregisterEventHotKey(hotkeyRef)
        }
        hotkeyRefs.removeAll()
        if let handlerRef {
            RemoveEventHandler(handlerRef)
        }
        handlerRef = nil
    }

    fileprivate func handle(event: EventRef?) -> OSStatus {
        guard let event else {
            return OSStatus(eventNotHandledErr)
        }
        switch GetEventKind(event) {
        case UInt32(kEventHotKeyPressed):
            emit(.trace("carbon-hotkey down"))
            if state.markPressed() {
                emit(.press(source: "carbon-hotkey"))
            }
            return noErr
        case UInt32(kEventHotKeyReleased):
            emit(.trace("carbon-hotkey up"))
            if state.markReleased() {
                emit(.release(source: "carbon-hotkey"))
            }
            return noErr
        default:
            return OSStatus(eventNotHandledErr)
        }
    }
}

private let untypeCarbonHotkeyEventHandler: EventHandlerUPP = { _, event, userInfo in
    guard let userInfo else {
        return OSStatus(eventNotHandledErr)
    }
    let monitor = Unmanaged<UntypeCarbonHotkeyMonitor>.fromOpaque(userInfo).takeUnretainedValue()
    return monitor.handle(event: event)
}

private enum UntypeHotkeyEvent: Sendable {
    case press(source: String)
    case release(source: String)
    case toggleOperator(OperatorKey, source: String)
    case selectionHotkey(source: String)
    case warning(String)
    /// Every raw down/up of the hotkey a listener sees, before deduplication,
    /// so a release that never arrives can be traced to the listener.
    case trace(String)
}

private final class UntypeHotkeySharedState: @unchecked Sendable {
    private let lock = NSLock()
    private var pressed = false
    private var hasReleaseHook = false

    func reset() {
        lock.lock()
        pressed = false
        hasReleaseHook = false
        lock.unlock()
    }

    func setReleaseHookAvailable(_ available: Bool) {
        lock.lock()
        hasReleaseHook = available
        lock.unlock()
    }

    func releaseHookAvailable() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return hasReleaseHook
    }

    func isPressed() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return pressed
    }

    func markPressed() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard !pressed else {
            return false
        }
        pressed = true
        return true
    }

    func markReleased() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard pressed else {
            return false
        }
        pressed = false
        return true
    }

    func togglePressed() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        pressed.toggle()
        return pressed
    }
}

private final class UntypeQuartzHotkeyEventTap {
    private let descriptor: UntypeHotkeyDescriptor
    private let selectionDescriptor: UntypeHotkeyDescriptor?
    private let state: UntypeHotkeySharedState
    private let emit: @Sendable (UntypeHotkeyEvent) -> Void
    private var eventTap: CFMachPort?
    private var runLoopSource: CFRunLoopSource?

    init(
        descriptor: UntypeHotkeyDescriptor,
        selectionDescriptor: UntypeHotkeyDescriptor?,
        state: UntypeHotkeySharedState,
        emit: @escaping @Sendable (UntypeHotkeyEvent) -> Void
    ) {
        self.descriptor = descriptor
        self.selectionDescriptor = selectionDescriptor
        self.state = state
        self.emit = emit
    }

    func start() -> Bool {
        let mask =
            CGEventMask(1 << CGEventType.keyDown.rawValue) |
            CGEventMask(1 << CGEventType.keyUp.rawValue) |
            CGEventMask(1 << CGEventType.flagsChanged.rawValue)
        guard let tap = CGEvent.tapCreate(
            tap: .cgSessionEventTap,
            place: .headInsertEventTap,
            options: .defaultTap,
            eventsOfInterest: mask,
            callback: untypeHotkeyEventTapCallback,
            userInfo: Unmanaged.passUnretained(self).toOpaque()
        ) else {
            return false
        }
        guard let source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0) else {
            CFMachPortInvalidate(tap)
            return false
        }
        eventTap = tap
        runLoopSource = source
        CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
        CGEvent.tapEnable(tap: tap, enable: true)
        return true
    }

    func stop() {
        if let source = runLoopSource {
            CFRunLoopRemoveSource(CFRunLoopGetMain(), source, .commonModes)
        }
        if let eventTap {
            CFMachPortInvalidate(eventTap)
        }
        runLoopSource = nil
        eventTap = nil
    }

    fileprivate func handle(type: CGEventType, event: CGEvent) -> Bool {
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            if let eventTap {
                CGEvent.tapEnable(tap: eventTap, enable: true)
            }
            emit(.warning("Quartz hotkey event tap was disabled by macOS and was re-enabled. If this repeats, grant Input Monitoring permission to the launching app."))
            return false
        }
        if isUntypeSyntheticKeyboardEvent(event) {
            return false
        }
        if type == .keyDown, descriptor.matches(event), event.getIntegerValueField(.keyboardEventAutorepeat) == 0 {
            emit(.trace("quartz-event-tap down"))
        } else if type == .keyUp || type == .flagsChanged, descriptor.releases(event) {
            emit(.trace("quartz-event-tap \(type == .keyUp ? "up" : "flags")"))
        }
        if type == .keyDown {
            if descriptor.matches(event), event.getIntegerValueField(.keyboardEventAutorepeat) != 0 {
                return true
            }
            if state.isPressed(),
               let key = descriptor.eventKey(event),
               let operatorKey = OperatorKey.hotkeyKey(key)
            {
                emit(.toggleOperator(operatorKey, source: "quartz-event-tap"))
                return true
            }
            if descriptor.matches(event) {
                if state.markPressed() {
                    emit(.press(source: "quartz-event-tap"))
                }
                return true
            }
            if !state.isPressed(), let selectionDescriptor, selectionDescriptor.matches(event) {
                if event.getIntegerValueField(.keyboardEventAutorepeat) == 0 {
                    emit(.selectionHotkey(source: "quartz-event-tap"))
                }
                return true
            }
            return false
        }
        if type == .keyUp || type == .flagsChanged {
            if state.isPressed(), descriptor.releases(event), state.markReleased() {
                emit(.release(source: "quartz-event-tap"))
                return type == .keyUp
            }
            return false
        }
        return false
    }
}

/// Return and Esc caught before the app in front sees them (the overlay
/// never takes the keyboard focus), only while they have a meaning for
/// untype: naming a meeting, or finishing a hands-free dictation turn.
/// Independent of the push-to-talk hotkey monitors; every other key, and
/// any key with a modifier, passes through untouched.
private final class UntypeReturnEscapeKeyTap {
    /// `true`: Return or Enter (confirm); `false`: Esc (cancel).
    private let onKey: @Sendable (Bool) -> Void
    private var eventTap: CFMachPort?
    private var runLoopSource: CFRunLoopSource?
    /// Keys whose press was caught, so their release is caught too.
    private var caught: Set<Int64> = []
    private static let returnKeys: Set<Int64> = [36, 76]
    private static let escapeKey: Int64 = 53
    /// Every other key the user presses, and their clicks, as far as they
    /// change what stands before the caret (never swallowed). Set before
    /// `start()`; nil: not watched.
    var onUserKeystroke: (@Sendable (UserKeystroke) -> Void)?
    /// A key that, pressed with a modifier, is untype's own hotkey and not
    /// a key of the user in the field.
    var ignoredShortcutKey: Int64?
    private static let backspaceKey: Int64 = 51
    /// Arrows, Home, End, Page Up, Page Down, forward Delete, Tab.
    private static let caretKeys: Set<Int64> = [123, 124, 125, 126, 115, 119, 116, 121, 117, 48]

    /// What a key press does to the text before the caret.
    static func keystroke(key: Int64, flags: CGEventFlags, characters: String) -> UserKeystroke? {
        // Control+J is a line feed: the new line of terminal prompts.
        if key == 38, flags.contains(.maskControl), flags.intersection([.maskCommand, .maskAlternate]).isEmpty {
            return .text("\n")
        }
        // Control+W erases the word before the caret in terminal prompts.
        if key == 13, flags.contains(.maskControl), flags.intersection([.maskCommand, .maskAlternate]).isEmpty {
            return .eraseWord
        }
        if !flags.intersection([.maskCommand, .maskControl]).isEmpty || caretKeys.contains(key) {
            return .move
        }
        if key == backspaceKey {
            // Option+Backspace erases the word before the caret.
            return flags.contains(.maskAlternate) ? .eraseWord : .erase
        }
        if returnKeys.contains(key) {
            return .text("\n")
        }
        let printable = characters.filter { !$0.unicodeScalars.contains { $0.properties.generalCategory == .control || (0xF700...0xF8FF).contains($0.value) } }
        return printable.isEmpty ? nil : .text(printable)
    }

    init(onKey: @escaping @Sendable (Bool) -> Void) {
        self.onKey = onKey
    }

    /// False when macOS does not allow the tap: the buttons still work.
    func start() -> Bool {
        if eventTap != nil {
            return true
        }
        var mask = CGEventMask(1 << CGEventType.keyDown.rawValue) | CGEventMask(1 << CGEventType.keyUp.rawValue)
        if onUserKeystroke != nil {
            mask |= CGEventMask(1 << CGEventType.leftMouseDown.rawValue)
        }
        guard let tap = CGEvent.tapCreate(
            tap: .cgSessionEventTap,
            place: .headInsertEventTap,
            options: .defaultTap,
            eventsOfInterest: mask,
            callback: untypeNamingKeyTapCallback,
            userInfo: Unmanaged.passUnretained(self).toOpaque()
        ) else {
            return false
        }
        guard let source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0) else {
            CFMachPortInvalidate(tap)
            return false
        }
        eventTap = tap
        runLoopSource = source
        caught = []
        CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
        CGEvent.tapEnable(tap: tap, enable: true)
        return true
    }

    func stop() {
        if let source = runLoopSource {
            CFRunLoopRemoveSource(CFRunLoopGetMain(), source, .commonModes)
        }
        if let eventTap {
            CFMachPortInvalidate(eventTap)
        }
        runLoopSource = nil
        eventTap = nil
        caught = []
    }

    /// True when the event is swallowed.
    fileprivate func handle(type: CGEventType, event: CGEvent) -> Bool {
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            if let eventTap {
                CGEvent.tapEnable(tap: eventTap, enable: true)
            }
            return false
        }
        if isUntypeSyntheticKeyboardEvent(event) {
            return false
        }
        if type == .leftMouseDown {
            onUserKeystroke?(.move)
            return false
        }
        let key = event.getIntegerValueField(.keyboardEventKeycode)
        if type == .keyUp {
            return caught.remove(key) != nil
        }
        guard type == .keyDown else {
            return false
        }
        let answers = (Self.returnKeys.contains(key) || key == Self.escapeKey)
            // With a modifier it is some app's shortcut, not an answer.
            && event.flags.intersection([.maskCommand, .maskControl, .maskAlternate, .maskShift]).isEmpty
        guard answers else {
            let isHotkey = key == ignoredShortcutKey
                && !event.flags.intersection([.maskCommand, .maskControl, .maskAlternate]).isEmpty
            if let onUserKeystroke, key != Self.escapeKey, !isHotkey {
                var length = 0
                var units = [UniChar](repeating: 0, count: 8)
                event.keyboardGetUnicodeString(maxStringLength: 8, actualStringLength: &length, unicodeString: &units)
                let characters = String(utf16CodeUnits: units, count: length)
                if let keystroke = Self.keystroke(key: key, flags: event.flags, characters: characters) {
                    onUserKeystroke(keystroke)
                }
            }
            return false
        }
        caught.insert(key)
        if event.getIntegerValueField(.keyboardEventAutorepeat) == 0 {
            onKey(key != Self.escapeKey)
        }
        return true
    }
}

private let untypeNamingKeyTapCallback: CGEventTapCallBack = { _, type, event, userInfo in
    guard let userInfo else {
        return Unmanaged.passUnretained(event)
    }
    let tap = Unmanaged<UntypeReturnEscapeKeyTap>.fromOpaque(userInfo).takeUnretainedValue()
    if tap.handle(type: type, event: event) {
        return nil
    }
    return Unmanaged.passUnretained(event)
}

private let untypeHotkeyEventTapCallback: CGEventTapCallBack = { _, type, event, userInfo in
    guard let userInfo else {
        return Unmanaged.passUnretained(event)
    }
    let tap = Unmanaged<UntypeQuartzHotkeyEventTap>.fromOpaque(userInfo).takeUnretainedValue()
    if tap.handle(type: type, event: event) {
        return nil
    }
    return Unmanaged.passUnretained(event)
}

private extension OperatorKey {
    static func hotkeyKey(_ key: String) -> OperatorKey? {
        switch key.uppercased() {
        case "R":
            return .refine
        case "T":
            return .translate
        case "C":
            return .clipboard
        case "I":
            return .input
        case "A":
            return .ask
        case "F":
            return .followup
        case "S":
            return .selection
        case "L":
            return .alternative
        case "W":
            return .screenshot
        case "X":
            return .windowText
        default:
            return nil
        }
    }
}

private struct UntypeHotkeyDescriptor: Sendable {
    let key: String
    let keyCode: CGKeyCode?
    let commandOrControl: Bool
    let control: Bool
    let command: Bool
    let option: Bool
    let shift: Bool

    init(_ raw: String) throws {
        let separator: Character = raw.contains("+") ? "+" : "-"
        let parts = raw
            .split(separator: separator)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        guard !parts.isEmpty else {
            throw UntypeError.invalidConfiguration("hotkey must not be empty.")
        }
        var commandOrControl = false
        var control = false
        var command = false
        var option = false
        var shift = false
        var key: String?
        for part in parts {
            switch UntypeHotkeyDescriptor.normalizedModifier(part) {
            case .commandOrControl:
                guard !commandOrControl else {
                    throw UntypeError.invalidConfiguration("Duplicate hotkey modifier: \(part).")
                }
                commandOrControl = true
            case .control:
                guard !control else {
                    throw UntypeError.invalidConfiguration("Duplicate hotkey modifier: \(part).")
                }
                control = true
            case .command:
                guard !command else {
                    throw UntypeError.invalidConfiguration("Duplicate hotkey modifier: \(part).")
                }
                command = true
            case .option:
                guard !option else {
                    throw UntypeError.invalidConfiguration("Duplicate hotkey modifier: \(part).")
                }
                option = true
            case .shift:
                guard !shift else {
                    throw UntypeError.invalidConfiguration("Duplicate hotkey modifier: \(part).")
                }
                shift = true
            case .none:
                guard key == nil else {
                    throw UntypeError.invalidConfiguration("hotkey must contain exactly one non-modifier key: \(raw).")
                }
                key = try UntypeHotkeyDescriptor.normalizedKey(part)
            }
        }
        guard let key else {
            throw UntypeError.invalidConfiguration("hotkey must include a non-modifier key: \(raw).")
        }
        if commandOrControl && (control || command) {
            throw UntypeError.invalidConfiguration("CommandOrControl cannot be combined with explicit Command or Control modifiers.")
        }
        self.key = key
        self.keyCode = UntypeHotkeyDescriptor.keyCodes[key]
        self.commandOrControl = commandOrControl
        self.control = control
        self.command = command
        self.option = option
        self.shift = shift
    }

    func matches(_ event: NSEvent) -> Bool {
        eventKey(event) == key && modifiersMatch(event.modifierFlags)
    }

    func releases(_ event: NSEvent) -> Bool {
        if event.type == .flagsChanged {
            return requiredModifierWasReleased(event.modifierFlags)
        }
        return eventKey(event) == key || requiredModifierWasReleased(event.modifierFlags)
    }

    func eventKey(_ event: NSEvent) -> String? {
        if let codeKey = UntypeHotkeyDescriptor.keyCodesByCode[CGKeyCode(event.keyCode)] {
            return codeKey
        }
        return try? UntypeHotkeyDescriptor.normalizedKey(event.charactersIgnoringModifiers ?? event.characters ?? "")
    }

    func matches(_ event: CGEvent) -> Bool {
        guard eventKey(event) == key else {
            return false
        }
        return modifiersMatch(event.flags)
    }

    func releases(_ event: CGEvent) -> Bool {
        eventKey(event) == key || requiredModifierWasReleased(event.flags)
    }

    func eventKey(_ event: CGEvent) -> String? {
        let code = CGKeyCode(event.getIntegerValueField(.keyboardEventKeycode))
        return UntypeHotkeyDescriptor.keyCodesByCode[code]
    }

    var carbonKeyCode: CGKeyCode? {
        keyCode
    }

    var carbonModifierCombinations: [UInt32] {
        let base = carbonModifierMask(
            control: control,
            command: command,
            option: option,
            shift: shift
        )
        if commandOrControl {
            return [
                carbonModifierMask(control: true, command: false, option: option, shift: shift),
                carbonModifierMask(control: false, command: true, option: option, shift: shift)
            ]
        }
        return [base]
    }

    private func modifiersMatch(_ flags: NSEvent.ModifierFlags) -> Bool {
        let normalized = flags.intersection(.deviceIndependentFlagsMask)
        return modifiersMatch(
            control: normalized.contains(.control),
            command: normalized.contains(.command),
            option: normalized.contains(.option),
            shift: normalized.contains(.shift)
        )
    }

    private func modifiersMatch(_ flags: CGEventFlags) -> Bool {
        modifiersMatch(
            control: flags.contains(.maskControl),
            command: flags.contains(.maskCommand),
            option: flags.contains(.maskAlternate),
            shift: flags.contains(.maskShift)
        )
    }

    private func modifiersMatch(control hasControl: Bool, command hasCommand: Bool, option hasOption: Bool, shift hasShift: Bool) -> Bool {
        guard hasOption == option, hasShift == shift else {
            return false
        }
        if commandOrControl {
            return hasControl != hasCommand
        }
        return hasControl == control && hasCommand == command
    }

    private func requiredModifierWasReleased(_ flags: NSEvent.ModifierFlags) -> Bool {
        let normalized = flags.intersection(.deviceIndependentFlagsMask)
        return requiredModifierWasReleased(
            control: normalized.contains(.control),
            command: normalized.contains(.command),
            option: normalized.contains(.option),
            shift: normalized.contains(.shift)
        )
    }

    private func requiredModifierWasReleased(_ flags: CGEventFlags) -> Bool {
        requiredModifierWasReleased(
            control: flags.contains(.maskControl),
            command: flags.contains(.maskCommand),
            option: flags.contains(.maskAlternate),
            shift: flags.contains(.maskShift)
        )
    }

    private func requiredModifierWasReleased(control hasControl: Bool, command hasCommand: Bool, option hasOption: Bool, shift hasShift: Bool) -> Bool {
        if commandOrControl {
            return !hasControl && !hasCommand
        }
        if control && !hasControl {
            return true
        }
        if command && !hasCommand {
            return true
        }
        if option && !hasOption {
            return true
        }
        if shift && !hasShift {
            return true
        }
        return false
    }

    private func carbonModifierMask(
        control hasControl: Bool,
        command hasCommand: Bool,
        option hasOption: Bool,
        shift hasShift: Bool
    ) -> UInt32 {
        var modifiers: UInt32 = 0
        if hasControl {
            modifiers |= UInt32(controlKey)
        }
        if hasCommand {
            modifiers |= UInt32(cmdKey)
        }
        if hasOption {
            modifiers |= UInt32(optionKey)
        }
        if hasShift {
            modifiers |= UInt32(shiftKey)
        }
        return modifiers
    }

    private enum Modifier {
        case commandOrControl
        case control
        case command
        case option
        case shift
    }

    private static func normalizedModifier(_ value: String) -> Modifier? {
        switch value.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "commandorcontrol", "cmdorctrl", "commandorctrl":
            return .commandOrControl
        case "control", "ctrl":
            return .control
        case "command", "cmd", "meta", "super":
            return .command
        case "option", "alt":
            return .option
        case "shift":
            return .shift
        default:
            return nil
        }
    }

    private static func normalizedKey(_ value: String) throws -> String {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        let lower = trimmed.lowercased()
        switch lower {
        case " ", "space", "spacebar":
            return "Space"
        case "`", "grave", "backquote":
            return "`"
        case "'", "apostrophe", "quote", "singlequote":
            return "'"
        case "esc", "escape":
            return "Escape"
        case "\r", "return", "enter":
            return "Enter"
        case "\t", "tab":
            return "Tab"
        case "del", "delete":
            return "Delete"
        case "backspace":
            return "Backspace"
        case "up", "arrowup":
            return "ArrowUp"
        case "down", "arrowdown":
            return "ArrowDown"
        case "left", "arrowleft":
            return "ArrowLeft"
        case "right", "arrowright":
            return "ArrowRight"
        case "pageup":
            return "PageUp"
        case "pagedown":
            return "PageDown"
        default:
            break
        }
        if trimmed.count == 1,
           let scalar = trimmed.unicodeScalars.first,
           !CharacterSet.whitespacesAndNewlines.contains(scalar)
        {
            return String(trimmed).uppercased()
        }
        let upper = trimmed.uppercased()
        if upper.range(of: #"^F(?:[1-9]|1[0-9]|2[0-4])$"#, options: .regularExpression) != nil {
            return upper
        }
        if trimmed.capitalized == "Home" || trimmed.capitalized == "End" {
            return trimmed.capitalized
        }
        throw UntypeError.invalidConfiguration("Unsupported hotkey key: \(value).")
    }

    private static let keyCodes: [String: CGKeyCode] = [
        "A": 0, "S": 1, "D": 2, "F": 3, "H": 4, "G": 5, "Z": 6, "X": 7,
        "C": 8, "V": 9, "B": 11, "Q": 12, "W": 13, "E": 14, "R": 15,
        "Y": 16, "T": 17, "1": 18, "2": 19, "3": 20, "4": 21, "6": 22,
        "5": 23, "=": 24, "9": 25, "7": 26, "-": 27, "8": 28, "0": 29,
        "]": 30, "O": 31, "U": 32, "[": 33, "I": 34, "P": 35, "Enter": 36,
        "L": 37, "J": 38, "'": 39, "K": 40, ";": 41, "\\": 42, ",": 43,
        "/": 44, "N": 45, "M": 46, ".": 47, "Tab": 48, "Space": 49,
        "`": 50, "Backspace": 51, "Escape": 53, "F5": 96, "F6": 97,
        "F7": 98, "F3": 99, "F8": 100, "F9": 101, "F11": 103, "F13": 105,
        "F16": 106, "F14": 107, "F10": 109, "F12": 111, "F15": 113,
        "Home": 115, "PageUp": 116, "Delete": 117, "F4": 118, "End": 119,
        "F2": 120, "PageDown": 121, "F1": 122, "ArrowLeft": 123,
        "ArrowRight": 124, "ArrowDown": 125, "ArrowUp": 126
    ]

    private static let keyCodesByCode: [CGKeyCode: String] = {
        var result: [CGKeyCode: String] = [:]
        for (key, code) in keyCodes {
            result[code] = key
        }
        return result
    }()
}

private func uiDiagnosticLine(_ error: Error) -> String {
    if let error = error as? UntypeError {
        return error.diagnosticLine
    }
    return "unknown: \(error.localizedDescription)"
}
// MARK: Meeting action items (plan-080)

extension UntypeUIModel {
    /// Reads the transcript so far with the LLM of Settings → LLM, lists
    /// its action items and saves them in the meeting folder.
    func findActionItems() {
        let transcript = transcriptFeed.text(for: .both)
        guard !transcript.isEmpty else {
            actionItems.failed("Nothing transcribed yet.")
            return
        }
        let llm: LLMConfig
        do {
            llm = try meetingOptions().llm
        } catch {
            actionItems.failed("The LLM is not set up: \(error.localizedDescription)")
            return
        }
        let name = transcriptFeed.meetingName
        let folder = transcriptFeed.meetingFolder
        let generation = actionItems.generation
        Task { @MainActor [weak self] in
            let model: TextRefining
            do {
                guard let built = try LLMRefinerFactory.makeAsker(config: llm, systemPrompt: MeetingActionItems.systemPrompt) else {
                    self?.actionItems.failed("Finding action items needs an LLM: turn it on in Settings → LLM.")
                    return
                }
                model = built
            } catch {
                self?.actionItems.failed("The LLM is not set up: \(error.localizedDescription)")
                return
            }
            defer { model.dispose() }
            self?.appendEvent("diagnostic.info: [untype] meeting action items: reading \(transcript.count) characters of transcript with \(llm.provider.rawValue) \(llm.model)")
            do {
                let items = try await MeetingActionItems.extract(transcript: transcript, meetingName: name, model: model)
                // A new recording started meanwhile: these items are not its.
                guard let self, self.actionItems.generation == generation else {
                    return
                }
                self.actionItems.finished(items)
                if let folder = self.transcriptFeed.meetingFolder ?? folder {
                    do {
                        try MeetingActionItems.save(items, in: folder)
                    } catch {
                        self.appendEvent("diagnostic.warning: [untype] meeting action items could not be saved: \(error.localizedDescription)")
                    }
                }
                self.appendEvent("diagnostic.info: [untype] meeting action items found: \(items.count)")
            } catch {
                guard self?.actionItems.generation == generation else {
                    return
                }
                self?.actionItems.failed("The action items could not be found: \(error.localizedDescription)")
                self?.appendEvent("diagnostic.warning: [untype] meeting action items failed: \(error.localizedDescription)")
            }
        }
    }

    /// Opens a Terminal window with Claude Code started on `item`, in the
    /// meeting folder.
    func launchClaude(on item: MeetingActionItem) {
        guard let folder = transcriptFeed.meetingFolder else {
            actionItems.noteLaunch(item, error: "The meeting folder is not known yet.")
            return
        }
        do {
            try ClaudeActionLauncher.launch(item, meetingName: transcriptFeed.meetingName, folder: folder)
            actionItems.noteLaunch(item, error: nil)
            appendEvent("diagnostic.info: [untype] Claude started on meeting action item \(item.id) in \(folder.lastPathComponent)")
        } catch {
            actionItems.noteLaunch(item, error: "Claude could not be started: \(error.localizedDescription)")
            appendEvent("diagnostic.warning: [untype] Claude could not be started on a meeting action item: \(error.localizedDescription)")
        }
    }
}
#endif
