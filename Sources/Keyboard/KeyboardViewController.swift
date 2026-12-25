import UIKit
import UniformTypeIdentifiers
import os

final class KeyboardViewController: UIInputViewController, UIGestureRecognizerDelegate {
    var store = KeyboardStore(canWriteGroup: false)
    var preferences = KeyboardPreferences()
    var palette = KeyboardPalette.make(.ocean)
    var engine = SuggestionEngine(language: KeyboardLanguage.english.pack, lexicons: [])
    var engineKey = ""
    var pack: LanguagePack { preferences.language.pack }
    /// Apple's spell checker, one for the whole keyboard rather than one per copy. Suggestions use it on their own
    /// queue, one copy at a time, so the lock never makes typing wait.
    nonisolated(unsafe) static let checker = UITextChecker()
    nonisolated(unsafe) static let checkerLock = NSLock()
    var requestedSupplementaryLexicon = false
    let decoder = GlideDecoder()
    let root = UIStackView()
    let toolbar = UIStackView()
    let suggestionBar = UIStackView()
    let content = UIView()
    var keys: UIStackView = KeyAreaView()
    var heightConstraint: NSLayoutConstraint?
    var panel: String? { didSet { if panel != oldValue { noteShownScreen() } } }
    var mode = "letters"
    var shift = false
    var capsLock = false
    var lastShift: TimeInterval = 0
    var lastSpace: TimeInterval = 0
    var correction: CorrectionRecord?
    var supplemental: [String] = []
    var protectedWords = Set<String>()
    var shortcuts: [String: String] = [:]
    var suggestionWork: DispatchWorkItem?
    let suggestionQueue = DispatchQueue(label: "com.wiantribe.keyboard.suggestions", qos: .userInitiated)
    var generation = 0
    var currentSuggestions: [WordSuggestion] = []
    var letterButtons: [KeyButton] = []
    weak var shiftKey: KeyButton?
    /// Made on the first key press that wants a tap feel, and let go when the copy goes off screen.
    var hapticGenerator: UISelectionFeedbackGenerator?
    var haptic: UISelectionFeedbackGenerator {
        if let generator = hapticGenerator { return generator }
        let generator = UISelectionFeedbackGenerator(); hapticGenerator = generator
        return generator
    }
    var swipeGesture: UIPanGestureRecognizer?
    var glidePath: [GlidePoint] = []
    var glideLayer = CAShapeLayer()
    var glideContext = ""
    var glideChoices: [String] = []
    var glideInserted = ""
    var glideShift = false
    var glideSuffix = ""
    var repeatDelete: Timer?
    var accentPopup: UIStackView?
    var accentValues: [String] = []
    var accentSelection = 0
    var onlineTask: Task<Void, Never>?
    // Writing assist panel state
    var writingAction: WritingAction?
    var writingTarget: KeyboardLanguage?
    var writingUndo: (original: String, replacement: String, documentID: UUID)?
    var writingDocumentID: UUID?
    var writingResult: String?
    var writingError: String?
    var writingVia = "on this iPhone"
    var writingStyleMenu = false
    var writingSourceText: WritingSource?
    /// The last text a writing tool read from the text box, so the next tool can work on the same text.
    var lastReadSource: WritingSource?
    /// True while the keyboard moves the cursor to read the text box; typing feedback waits until it is done.
    var readingText = false
    var clipboardTimer: Timer?
    var freshClip: (text: String, date: Date)?
    /// True when the clipboard changed but iOS withheld its text (Paste from Other Apps is set to Ask or Deny).
    var clipboardBlocked = false
    /// Like Samsung's keyboard, the top row shows tool icons when you aren't typing and word suggestions while you are.
    var toolbarExpanded = true
    /// An unconfirmed restart never disables dictionary, multilingual or emoji features.
    var safeMode = false
    var crashNotice = false
    var lastActiveMark: TimeInterval = 0
    /// A pending write of learned words; see scheduleLearningSave().
    var learningSave: DispatchWorkItem?
    var unsavedSince: TimeInterval = 0
    /// Recently used emoji for suggestions, read from storage once rather than on every key press.
    var recentEmojiCache: [String]?
    /// Counts this keyboard in the memory report, to spot old keyboards that were never freed.
    let instanceCounter = KeyboardInstanceCounter()
    /// When iOS made this copy, so the report can say how long it keeps old ones.
    let createdAt = Date()
    /// Live heap when this copy's view began loading, and what hidden copies had freed by then. A moment after the
    /// copy first shows, the difference is what one new copy costs.
    var heapAtLoad: UInt64 = 0
    var hiddenFreedAtLoad: Int64 = 0
    var measuredNewCopy = false
    /// Every keyboard copy alive in this process, to count in the report how many still hold their keys.
    static let liveCopies = NSHashTable<KeyboardViewController>.weakObjects()
    /// The copy most recently shown. Only one keyboard is on screen at a time.
    static weak var onScreen: KeyboardViewController?
    /// When the last memory warning was recorded. iOS sends each warning to every copy.
    static var lastMemoryWarning: TimeInterval = 0
    /// Set once this process has checked whether the previous one ended unexpectedly.
    static var checkedRestart = false
    /// True while this copy is off screen with its keys and panels freed. viewWillAppear builds them again.
    var releasedViews = false
    /// True while the app this copy types into is in the background.
    var hostInBackground = false
    var keyPreview: KeyPreview?
    /// While searching emoji, typed letters go into this query instead of the document.
    var searchMode: SearchMode? { didSet { if searchMode != oldValue { noteShownScreen() } } }
    var searchQuery = ""
    var clipQuery = ""
    var emojiQuery = ""
    var emojiGroup = 0 // -1 is recently used
    var mediaTab = "emoji"
    var handwriting: HandwritingSupport?
    var usingDarkPalette = true

    override func loadView() {
        heapAtLoad = MemoryMeter.liveHeap; hiddenFreedAtLoad = MemoryMeter.hiddenFreedTotal
        // A custom input view lets the keyboard play the system key click. It is decoded rather than made in code,
        // so iOS can free it with the copy; see KeyboardInputView.make().
        let input = KeyboardInputView.make()
        inputView = input
        view = input
    }

    deinit {
        // If iOS keeps this copy's root view after letting the copy go, the keyboard's own views must not stay
        // with it. Removing them from the root view lets them go with the copy.
        let ours: [UIView] = [root, keyPreview, accentPopup].compactMap { $0 }
        if Thread.isMainThread {
            MainActor.assumeIsolated { ours.forEach { $0.removeFromSuperview() } }
        } else {
            DispatchQueue.main.async { ours.forEach { $0.removeFromSuperview() } }
        }
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        MemoryMeter.markStart()
        Self.liveCopies.add(self)
        // A restart is counted only when the keyboard was in use moments ago and never closed. iOS also
        // removes keyboards left open in a backgrounded app; that is normal and is not counted.
        // Either way dictionary, multilingual and emoji features stay enabled. A restart starts a new
        // keyboard process, so only its first copy checks; later copies are other apps' keyboards.
        if !Self.checkedRestart {
            Self.checkedRestart = true
            if store.sessionOpen, let active = store.sessionActiveAt, abs(Date().timeIntervalSince(active)) < 90 {
                store.unexpectedCloses += 1
                store.lastRestartNote = store.sessionMemoryNote
            }
            // A new build starts its health counts from zero, so a report describes only the build installed.
            let build = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? ""
            if store.healthBuild != build {
                store.resetHealthCounters(); MemoryMeter.resetScreenPeaks(); store.healthBuild = build
            }
            _ = Self.checker // made here, on the main thread, before suggestions use it on their queue
        }
        store.sessionOpen = false
        let center = NotificationCenter.default
        for name in [NSNotification.Name.NSExtensionHostWillResignActive, .NSExtensionHostDidEnterBackground] {
            center.addObserver(self, selector: #selector(hostBecameInactive), name: name, object: nil)
        }
        center.addObserver(self, selector: #selector(hostBecameActive(_:)), name: .NSExtensionHostDidBecomeActive, object: nil)
        center.addObserver(self, selector: #selector(hostEnteredBackground(_:)), name: .NSExtensionHostDidEnterBackground, object: nil)
        center.addObserver(self, selector: #selector(hostWillEnterForeground(_:)), name: .NSExtensionHostWillEnterForeground, object: nil)
        hasDictationKey = false // Keep Apple's system dictation button where iOS provides one.
        view.isMultipleTouchEnabled = true // overlapping taps from fast typing
        root.axis = .vertical; root.spacing = 5
        root.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(root)
        NSLayoutConstraint.activate([
            root.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 4),
            root.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -4),
            root.topAnchor.constraint(equalTo: view.topAnchor, constant: 4),
            root.bottomAnchor.constraint(equalTo: view.bottomAnchor, constant: -5)
        ])
        toolbar.axis = .horizontal; toolbar.distribution = .fillEqually; toolbar.spacing = 3
        suggestionBar.axis = .horizontal; suggestionBar.distribution = .fillEqually; suggestionBar.spacing = 3
        root.addArrangedSubview(toolbar); root.addArrangedSubview(suggestionBar); root.addArrangedSubview(content)
        toolbar.heightAnchor.constraint(equalToConstant: 38).isActive = true
        suggestionBar.heightAnchor.constraint(equalToConstant: 38).isActive = true
        suggestionBar.distribution = .fill
        // viewWillAppear builds the keys once, with the host field's current appearance.
        registerForTraitChanges([UITraitUserInterfaceStyle.self]) { (controller: KeyboardViewController, _: UITraitCollection) in
            // A copy that is off screen picks up the new appearance when it shows again.
            if !controller.releasedViews && controller.preferences.theme == .auto && controller.wantsDarkPalette != controller.usingDarkPalette { controller.reloadPreferences() }
        }
    }

    func loadSupplementaryLexiconIfNeeded() {
        guard !requestedSupplementaryLexicon else { return }
        requestedSupplementaryLexicon = true
        requestSupplementaryLexicon { [weak self] lexicon in
            DispatchQueue.main.async {
                guard let self else { return }
                self.supplemental = lexicon.entries.map(\.documentText)
                self.protectedWords = Set(lexicon.entries.map { $0.documentText.lowercased() })
                for entry in lexicon.entries where entry.userInput != entry.documentText {
                    self.shortcuts[entry.userInput] = entry.documentText
                }
                self.refreshSuggestions()
            }
        }
    }

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        hostInBackground = false
        prepareToShow()
    }

    /// Builds the keys, toolbar and panels from the saved settings, as every time the keyboard shows.
    func prepareToShow() {
        Self.onScreen = self
        // Copies out of every window, or whose app is in the background, aren't shown: free their keys now
        // rather than waiting for a memory warning.
        for other in Self.liveCopies.allObjects where other !== self && !other.releasedViews
            && (other.viewIfLoaded?.window == nil || other.hostInBackground) {
            other.releaseHiddenViews()
        }
        noteShownScreen() // ends the time the keyboard was closed, before anything is rebuilt
        toolbarExpanded = !crashNotice
        // Keys built from nothing (a new copy, or one that freed them) are measured for the memory report.
        let fresh = releasedViews || letterButtons.isEmpty, before = fresh ? MemoryMeter.liveHeap : 0
        reloadPreferences()
        if fresh { MemoryMeter.noteKeysBuilt(Int64(MemoryMeter.liveHeap) - Int64(before)) }
        store.sessionOpen = true; markActive(force: true)
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        // Clipboard IPC and supplementary dictionary setup must not delay the first keyboard frame.
        DispatchQueue.main.async { [weak self] in
            guard let self, self.view.window != nil else { return }
            self.startClipboardWatch()
            self.loadSupplementaryLexiconIfNeeded()
        }
        // What a new copy costs, measured once it has been on screen for a moment. The first copy in a process also
        // loads what all copies share (dictionaries, emoji), so only later copies are counted.
        if !measuredNewCopy {
            measuredNewCopy = true
            if KeyboardInstanceCounter.life.counts.made > 1 {
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in
                    guard let self else { return }
                    let grew = Int64(MemoryMeter.liveHeap) - Int64(self.heapAtLoad)
                    MemoryMeter.noteNewCopy(grew + MemoryMeter.hiddenFreedTotal - self.hiddenFreedAtLoad)
                }
            }
        }
        // Build the emoji tables just after the keyboard appears, off the first-frame path.
        if preferences.emojiPredictions && !safeMode && !EmojiCatalog.shared.isWarm {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { [weak self] in
                guard self?.view.window != nil else { return }
                MemoryMeter.measure(.emoji) { EmojiCatalog.shared.warmUp() }
            }
        }
    }

    override func viewWillDisappear(_ animated: Bool) {
        super.viewWillDisappear(animated)
        store.sessionOpen = false
        saveLearning()
        clipboardTimer?.invalidate(); clipboardTimer = nil
        searchMode = nil; searchQuery = ""; handwriting?.stop()
        repeatDelete?.invalidate(); repeatDelete = nil
        suggestionWork?.cancel(); onlineTask?.cancel()
        if writingResult == nil { writingAction = nil } // a cancelled request must not reopen as a permanent "Working…"
        removeAccentPopup()
    }

    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        if Self.onScreen === self { Self.onScreen = nil }
        if Self.onScreen == nil { MemoryMeter.noteScreen("closed"); store.recordMemoryPeaks(MemoryMeter.peaksByScreen) }
        releaseHiddenViews()
    }

    /// iOS can keep a keyboard copy alive for every app left with the keyboard open, and each copy
    /// holds its own keys, toolbar and panels. A copy that is off screen frees them. viewWillAppear
    /// builds them again from the saved settings, as it does every time the keyboard shows.
    func releaseHiddenViews() {
        guard isViewLoaded, !releasedViews else { return }
        releasedViews = true
        let before = MemoryMeter.liveHeap
        suggestionWork?.cancel(); suggestionWork = nil; generation += 1
        onlineTask?.cancel(); if writingResult == nil { writingAction = nil }
        repeatDelete?.invalidate(); repeatDelete = nil
        clipboardTimer?.invalidate(); clipboardTimer = nil
        autoreleasepool {
            removeAccentPopup(); keyPreview?.removeFromSuperview(); keyPreview = nil
            handwriting?.stop(); handwriting = nil
            clear(toolbar); clear(suggestionBar)
            content.subviews.forEach { $0.removeFromSuperview() }
            glideLayer.removeFromSuperlayer(); glidePath = []
            keys = KeyAreaView(); letterButtons = []; swipeGesture = nil
            currentSuggestions = []; recentEmojiCache = nil
            hapticGenerator = nil
        }
        lastReadSource = nil // text read for a writing tool doesn't stay in a hidden copy
        // Dictionaries too: the shared cache keeps only a few and lets the rest go after a language change or a
        // memory warning, but a hidden copy holding its own would keep them, about 2 MB a language. In build 38,
        // 32 copies without keys still held 134 MB. They load again from the cache when the copy shows.
        engine = SuggestionEngine(language: pack, lexicons: []); engineKey = ""
        supplemental = []; protectedWords = []; shortcuts = [:]; requestedSupplementaryLexicon = false
        MemoryMeter.noteHidden(liveBefore: before)
    }

    /// The "Memory now" figures: memory used, keyboard copies alive and how many still hold their keys.
    static func memoryReport() -> String {
        let copies = liveCopies.allObjects
        var census = CopyCensus()
        let life = KeyboardInstanceCounter.life.counts
        census.alive = life.made - life.freed; census.made = life.made; census.freed = life.freed
        census.withKeys = copies.filter { $0.isViewLoaded && !$0.releasedViews }.count
        census.withDictionaries = copies.filter { !$0.engine.lexicons.isEmpty }.count
        census.inWindow = copies.filter { $0.viewIfLoaded?.window != nil }.count
        census.appAway = copies.filter(\.hostInBackground).count
        census.unlinked = copies.filter { $0.extensionContext == nil }.count
        census.oldestMinutes = Int((copies.map { -$0.createdAt.timeIntervalSinceNow }.max() ?? 0) / 60)
        return MemoryMeter.report(census)
    }

    /// The app using the keyboard left the screen. iOS may now remove the keyboard without telling it.
    @objc func hostBecameInactive() {
        store.sessionOpen = false; saveLearning()
        MemoryMeter.noteScreen(Self.onScreen?.diagnosticScreen ?? "closed")
        store.recordMemoryPeaks(MemoryMeter.peaksByScreen)
    }

    @objc func hostBecameActive(_ note: Notification) {
        if isAboutMyHost(note) { showAgainAfterBackground() }
        guard isViewLoaded, view.window != nil else { return }
        store.sessionOpen = true; markActive(force: true)
    }

    /// iOS keeps a keyboard copy, keys and all, for every app left with the keyboard open, and tells it neither
    /// that it was hidden nor that it shows again; 24 copies held 121 MB in a tester's report. So a copy frees
    /// its keys and panels when its own app goes to the background, and builds them again when it returns.
    @objc func hostEnteredBackground(_ note: Notification) {
        guard isAboutMyHost(note) else { return }
        hostInBackground = true
        if Self.onScreen === self { Self.onScreen = nil }
        // A moment later, so the app switcher's snapshot of the app still shows the keys.
        DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [weak self] in
            guard let self, self.hostInBackground else { return }
            self.releaseHiddenViews()
        }
    }

    @objc func hostWillEnterForeground(_ note: Notification) {
        guard isAboutMyHost(note) else { return }
        showAgainAfterBackground()
    }

    /// The app this copy types into is back: rebuild what was freed before the keyboard shows.
    func showAgainAfterBackground() {
        hostInBackground = false
        guard releasedViews, isViewLoaded else { return }
        prepareToShow()
        DispatchQueue.main.async { [weak self] in self?.startClipboardWatch(); self?.loadSupplementaryLexiconIfNeeded() }
    }

    /// iOS sends app notifications to every keyboard copy in the process, with the extension context of the
    /// app concerned as the object.
    func isAboutMyHost(_ note: Notification) -> Bool {
        guard let context = extensionContext, let object = note.object as AnyObject? else { return false }
        return object === context
    }

    /// Notes that the keyboard is in use, at most once every few seconds so typing stays fast.
    func markActive(force: Bool = false) {
        let now = Date.timeIntervalSinceReferenceDate
        guard force || now - lastActiveMark > 5 else { return }
        lastActiveMark = now
        store.sessionActiveAt = Date()
        // Screen name and megabytes only, so the report can say what came before an unexpected restart.
        store.sessionMemoryNote = "\(diagnosticScreen) screen, \(MemoryMeter.footprint / 1_048_576) MB used, \(Self.memoryHeadroomMB) MB left, \(KeyboardInstanceCounter.count) keyboard copies"
    }

    /// Learned words are written once typing pauses for two seconds, and at the latest every
    /// 15 seconds, so saving them never slows a key press. Closing the keyboard saves them too.
    func scheduleLearningSave() {
        guard KeyboardStore.hasUnsavedLearning else { return }
        let now = Date.timeIntervalSinceReferenceDate
        if let pending = learningSave {
            // Typing without a pause: stop postponing once words have waited a while.
            guard now - unsavedSince < 15 else { return }
            pending.cancel()
        } else { unsavedSince = now }
        let work = DispatchWorkItem { [weak self] in self?.saveLearning() }
        learningSave = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 2, execute: work)
    }

    func saveLearning() {
        learningSave?.cancel(); learningSave = nil
        store.saveLearning()
    }

    /// Recently used emoji, read from storage once and then kept in memory.
    func recentlyUsedEmoji() -> [String] {
        if let cached = recentEmojiCache { return cached }
        let list = store.recentEmoji
        recentEmojiCache = list
        return list
    }

    /// Records an emoji the person typed, for the recent list and emoji suggestions.
    func useEmoji(_ emoji: String) {
        store.useEmoji(emoji); recentEmojiCache = nil
    }

    /// Megabytes this keyboard can still use before iOS closes it for using too much memory.
    static var memoryHeadroomMB: Int { Int(os_proc_available_memory() / 1_048_576) }

    /// The screen in use, for the memory report. Never includes anything typed.
    var diagnosticScreen: String { searchMode != nil ? "search" : (panel ?? "typing") }

    /// Credits memory to the screen that was shown, the moment the screen changes and before the new one is
    /// built. Only the copy on screen counts; a hidden copy changing its state is not a screen change.
    func noteShownScreen() { if Self.onScreen === self { MemoryMeter.noteScreen(diagnosticScreen) } }

    override func textDidChange(_ textInput: UITextInput?) {
        super.textDidChange(textInput)
        guard !readingText else { return } // the keyboard is moving the cursor to read the text box
        guard !releasedViews else {
            // Shown again without iOS saying so: build the keys now. A hidden copy waits until it shows.
            if !hostInBackground && view.window != nil { prepareToShow() }
            return
        }
        if let correction, !correction.canUndo(context: before) { self.correction = nil }
        if !before.hasSuffix(glideSuffix) { glideChoices = [] }
        if preferences.theme == .auto && wantsDarkPalette != usingDarkPalette { reloadPreferences() }
        updateShift()
        refreshSuggestions()
    }


    /// Auto theme follows the text field's keyboard appearance, then the system light/dark setting.
    var wantsDarkPalette: Bool {
        switch textDocumentProxy.keyboardAppearance ?? .default {
        case .dark: return true
        case .light: return false
        default: return traitCollection.userInterfaceStyle == .dark
        }
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        glideLayer.frame = content.bounds
        // iPad keys get more room; landscape iPhone keeps the keyboard short so the text stays visible.
        let base = CGFloat(preferences.height) * (traitCollection.userInterfaceIdiom == .pad ? 1.2 : 1) + (panel == "emoji" ? 80 : 0)
        let wantedHeight = traitCollection.verticalSizeClass == .compact ? min(base, 205) : base
        if heightConstraint?.constant != wantedHeight { heightConstraint?.constant = wantedHeight }
    }

    var before: String { textDocumentProxy.documentContextBeforeInput ?? "" }
    var currentWord: String { TextContext.currentWord(in: before) }
    var plainTextField: Bool {
        let type = textDocumentProxy.keyboardType ?? .default
        return ![.emailAddress, .URL, .numberPad, .decimalPad, .phonePad, .namePhonePad, .asciiCapableNumberPad].contains(type)
    }

    func reloadPreferences() {
        releasedViews = false
        // Write what was learned, then reread storage so changes made in the app are picked up.
        learningSave?.cancel(); learningSave = nil
        store.reloadLearning()
        recentEmojiCache = nil
        store = KeyboardStore(canWriteGroup: hasFullAccess)
        preferences = store.preferences
        usingDarkPalette = wantsDarkPalette
        palette = .make(preferences.theme, dark: usingDarkPalette, accent: preferences.accent, borders: preferences.keyBorders)
        keyPreview?.removeFromSuperview(); keyPreview = nil
        view.backgroundColor = palette.background
        primaryLanguage = pack.primaryLanguage
        let others = preferences.multilingual ? preferences.activeLanguages : []
        let key = ([preferences.language] + others).map(\.code).joined(separator: ",")
        if key != engineKey { loadEngine(primary: preferences.language, others: Array(others.prefix(safeMode ? 0 : 3)), key: key) }
        if heightConstraint == nil {
            heightConstraint = view.heightAnchor.constraint(equalToConstant: preferences.height)
            heightConstraint?.priority = UILayoutPriority(999)
            heightConstraint?.isActive = true
        } else { heightConstraint?.constant = preferences.height }
        updateShift(rebuild: false)
        rebuildToolbar(); rebuildContent(); refreshSuggestions()
    }

    /// Dictionaries load in the background so the keys appear at once; iOS replaces a keyboard
    /// that is slow to start with its own. Suggestions begin as soon as the dictionary is ready.
    func loadEngine(primary: KeyboardLanguage, others: [KeyboardLanguage], key: String) {
        engineKey = key
        engine = SuggestionEngine(language: primary.pack, lexicons: [])
        suggestionQueue.async { [weak self] in
            let loaded = MemoryMeter.measure(.dictionaries) { autoreleasepool { SuggestionEngine.make(primary: primary, others: others) } }
            DispatchQueue.main.async {
                guard let self, self.engineKey == key else { return }
                self.engine = loaded
                self.refreshSuggestions()
            }
        }
    }

    override func didReceiveMemoryWarning() {
        super.didReceiveMemoryWarning()
        // Free everything that can be reloaded, so iOS doesn't close the keyboard.
        suggestionWork?.cancel(); keyPreview?.removeFromSuperview(); keyPreview = nil
        // iOS sends the same warning to every keyboard copy it keeps. A copy that is off screen frees its keys and panels.
        if Self.onScreen !== self && (viewIfLoaded?.window == nil || hostInBackground) { releaseHiddenViews() }
        // The rest is shared by all copies, so only the first copy to hear a warning records it and trims.
        let now = Date.timeIntervalSinceReferenceDate
        guard now - Self.lastMemoryWarning > 2 else { return }
        Self.lastMemoryWarning = now
        let screen = Self.onScreen?.diagnosticScreen ?? "closed"
        MemoryMeter.noteScreen(screen)
        store.memoryWarnings += 1
        store.recordMemoryWarning(screen: screen, headroomMB: Self.memoryHeadroomMB, detail: Self.memoryReport())
        MemoryMeter.giveBackFreeMemory(now: true)
        store.recordMemoryPeaks(MemoryMeter.peaksByScreen)
        // Preserve active dictionaries and language features; trim only inactive cache entries.
        let active = Set((Self.onScreen ?? self).engine.lexicons.map(\.code))
        MemoryMeter.measure(.dictionaries) { LexiconCache.shared.trim(keeping: active) }
        MemoryMeter.measure(.emoji) { EmojiCatalog.shared.releaseKeywords() }
        // Learned words wait in memory; write them now in case iOS closes the keyboard.
        saveLearning()
    }

    func savePreferences() {
        store.preferences = preferences
        reloadPreferences()
        startClipboardWatch()
    }

    func clear(_ stack: UIStackView) {
        stack.arrangedSubviews.forEach { stack.removeArrangedSubview($0); $0.removeFromSuperview() }
    }

    func button(_ title: String, function: Bool = false, action: @escaping () -> Void) -> KeyButton {
        let key = KeyButton(title: title, palette: palette, function: function)
        key.onTap = { [weak self] in self?.feedback(); action() }
        return key
    }

    func feedback() {
        if preferences.keySounds { UIDevice.current.playInputClick() }
        if preferences.haptics && hasFullAccess { haptic.selectionChanged(); haptic.prepare() }
    }

    /// Shows the enlarged character above a key while it is held down.
    func addPreview(to key: KeyButton) {
        guard preferences.keyPreview, !UIAccessibility.isVoiceOverRunning else { return }
        key.addTarget(self, action: #selector(showKeyPreview(_:)), for: [.touchDown, .touchDragEnter])
        key.addTarget(self, action: #selector(hideKeyPreview), for: [.touchUpInside, .touchUpOutside, .touchCancel, .touchDragExit])
    }

    @objc func showKeyPreview(_ key: KeyButton) {
        guard let title = key.title(for: .normal), !title.isEmpty else { return }
        let preview = keyPreview ?? KeyPreview(palette: palette)
        if preview.superview == nil { view.addSubview(preview); keyPreview = preview }
        preview.show(title, over: key.convert(key.bounds, to: view), in: view.bounds)
    }

    @objc func hideKeyPreview() { keyPreview?.isHidden = true }

    func rebuildToolbar() {
        clear(toolbar)
        toolbar.distribution = .fillEqually
        if searchMode != nil { buildSearchToolbar(); updateTopBar(); return }
        if panel != nil {
            toolbar.addArrangedSubview(iconButton("keyboard", label: "Back to keyboard") { [weak self] in self?.showPanel(nil) })
        } else {
            let languageKey = button(preferences.language.shortTitle) { [weak self] in self?.cycleLanguage() }
            languageKey.backgroundColor = .clear; languageKey.normalColor = .clear; languageKey.layer.shadowOpacity = 0; languageKey.layer.borderWidth = 0
            languageKey.titleLabel?.font = .systemFont(ofSize: KeyButton.fontSize(14), weight: .semibold)
            languageKey.accessibilityLabel = "Language: \(preferences.language.pack.englishName)"
            languageKey.accessibilityHint = "Switches language. Hold to choose languages"
            let hold = UILongPressGestureRecognizer(target: self, action: #selector(openLanguages(_:)))
            languageKey.addGestureRecognizer(hold)
            toolbar.addArrangedSubview(languageKey)
        }
        let tools: [(String, String, String)] = [
            ("face.smiling", "emoji", "Emoji"), ("doc.on.clipboard", "clips", "Clipboard"),
            ("sparkles", "writing", "AI writing assist"), ("translate", "translate", "Translate"),
            ("pencil.and.scribble", "handwriting", "Handwriting"), ("character.cursor.ibeam", "edit", "Text editing"),
            ("gearshape", "settings", "Keyboard settings")]
        for (symbol, identifier, label) in tools {
            // Tapping the open tool again returns to the letters, as on Android.
            toolbar.addArrangedSubview(iconButton(symbol, label: label, selected: panel == identifier) { [weak self] in
                guard let self else { return }
                self.showPanel(self.panel == identifier ? nil : identifier)
            })
        }
        if panel != nil && needsInputModeSwitchKey {
            let globe = KeyButton(title: "🌐", palette: palette, function: true)
            globe.accessibilityLabel = "Next keyboard"
            globe.addTarget(self, action: #selector(handleInputModeList(from:with:)), for: .allTouchEvents)
            toolbar.addArrangedSubview(globe)
        }
        toolbar.addArrangedSubview(iconButton("keyboard.chevron.compact.down", label: "Hide keyboard") { [weak self] in self?.dismissKeyboard() })
        updateTopBar()
    }

    /// A flat toolbar icon in Samsung's style, using Apple's SF Symbols.
    func iconButton(_ symbol: String, label: String, selected: Bool = false, action: @escaping () -> Void) -> KeyButton {
        let key = button("", action: action)
        let configuration = UIImage.SymbolConfiguration(pointSize: KeyButton.fontSize(18), weight: .regular)
        key.setImage(UIImage(systemName: symbol, withConfiguration: configuration), for: .normal)
        key.tintColor = selected ? palette.accent : palette.text
        key.normalColor = selected ? palette.key : .clear
        key.backgroundColor = key.normalColor
        key.layer.shadowOpacity = 0; key.layer.borderWidth = 0
        key.accessibilityLabel = label
        if selected { key.accessibilityTraits.insert(.selected) }
        return key
    }

    /// Shows either the tool icons or the suggestions while typing; panels and search show both rows.
    func updateTopBar() {
        let typing = panel == nil && searchMode == nil
        toolbar.isHidden = panel == "emoji" || (typing && !toolbarExpanded)
        suggestionBar.isHidden = panel == "emoji" || (typing && toolbarExpanded)
    }

    func collapseToolbar() {
        guard toolbarExpanded, panel == nil, searchMode == nil else { return }
        toolbarExpanded = false; updateTopBar()
    }

    /// The small button at the start of the suggestion row that brings the tool icons back.
    func toolbarToggle() -> KeyButton {
        let key = iconButton("square.grid.2x2", label: "Show tools") { [weak self] in
            self?.toolbarExpanded = true; self?.updateTopBar()
        }
        key.widthAnchor.constraint(equalToConstant: 40).isActive = true
        return key
    }

    @objc func openLanguages(_ gesture: UILongPressGestureRecognizer) {
        guard gesture.state == .began else { return }
        (gesture.view as? KeyButton)?.longPressConsumed = true
        showPanel("languages")
    }

    func cycleLanguage() {
        let all = preferences.activeLanguages
        guard all.count > 1 else { showPanel("languages"); return }
        preferences.language = all[((all.firstIndex(of: preferences.language) ?? 0) + 1) % all.count]
        correction = nil; glideChoices = []; savePreferences()
    }

    func showPanel(_ identifier: String?) {
        panel = identifier
        onlineTask?.cancel()
        writingAction = nil; writingResult = nil; writingError = nil; writingStyleMenu = false
        // The title is set first so a panel can replace it with its own hint while building.
        if identifier != nil { setStatus(panelTitle) }
        rebuildToolbar(); rebuildContent()
        if identifier == nil { refreshSuggestions() }
        updateTopBar()
        markActive(force: true) // notes the new screen and its memory
    }

    var panelTitle: String {
        switch panel { case "emoji": return "Emoji"; case "clips": return "Clipboard"; case "writing": return "AI writing assist"; case "translate": return "Translate"; case "edit": return "Text editing"; case "handwriting": return "Write with your finger"; case "languages": return "Languages"; default: return "Make it yours" }
    }

    func rebuildContent() {
        repeatDelete?.invalidate(); repeatDelete = nil
        removeAccentPopup()
        content.subviews.forEach { $0.removeFromSuperview() }
        glideLayer.removeFromSuperlayer()
        letterButtons = []
        handwriting?.stop(); handwriting = nil
        if let panel, buildCustomPanel(panel) { return }
        if let panel {
            let scroll = UIScrollView(); scroll.translatesAutoresizingMaskIntoConstraints = false
            content.addSubview(scroll)
            NSLayoutConstraint.activate([scroll.leadingAnchor.constraint(equalTo: content.leadingAnchor), scroll.trailingAnchor.constraint(equalTo: content.trailingAnchor), scroll.topAnchor.constraint(equalTo: content.topAnchor), scroll.bottomAnchor.constraint(equalTo: content.bottomAnchor)])
            let stack = UIStackView(); stack.axis = .vertical; stack.spacing = 8; stack.translatesAutoresizingMaskIntoConstraints = false
            scroll.addSubview(stack)
            NSLayoutConstraint.activate([stack.leadingAnchor.constraint(equalTo: scroll.contentLayoutGuide.leadingAnchor, constant: 5), stack.trailingAnchor.constraint(equalTo: scroll.contentLayoutGuide.trailingAnchor, constant: -5), stack.topAnchor.constraint(equalTo: scroll.contentLayoutGuide.topAnchor, constant: 3), stack.bottomAnchor.constraint(equalTo: scroll.contentLayoutGuide.bottomAnchor, constant: -6), stack.widthAnchor.constraint(equalTo: scroll.frameLayoutGuide.widthAnchor, constant: -10)])
            switch panel { case "clips": buildClipboard(stack); case "languages": buildLanguages(stack); default: buildSettings(stack) }
            return
        }
        keys = KeyAreaView(); keys.axis = .vertical; keys.distribution = .fillEqually; keys.spacing = 6
        keys.translatesAutoresizingMaskIntoConstraints = false
        content.addSubview(keys)
        let width = keys.widthAnchor.constraint(equalTo: content.widthAnchor, multiplier: preferences.handMode == .full ? 1 : 0.86)
        let anchor: NSLayoutConstraint
        switch preferences.handMode {
        case .full: anchor = keys.centerXAnchor.constraint(equalTo: content.centerXAnchor)
        case .left: anchor = keys.leadingAnchor.constraint(equalTo: content.leadingAnchor)
        case .right: anchor = keys.trailingAnchor.constraint(equalTo: content.trailingAnchor)
        }
        NSLayoutConstraint.activate([width, anchor, keys.topAnchor.constraint(equalTo: content.topAnchor), keys.bottomAnchor.constraint(equalTo: content.bottomAnchor)])
        if mode == "letters" { buildLetters() } else { buildSymbols() }
        buildBottomRow()
        glideLayer.strokeColor = palette.accent.cgColor; glideLayer.lineWidth = 4
        glideLayer.fillColor = UIColor.clear.cgColor; glideLayer.lineCap = .round; glideLayer.lineJoin = .round
        content.layer.addSublayer(glideLayer)
        let pan = DeliberatePanGestureRecognizer(target: self, action: #selector(glide(_:)))
        // A swipe starts only after the finger crosses most of a key, so quick taps stay taps.
        pan.startDistance = max(26, min(40, (view.bounds.width > 0 ? view.bounds.width : 375) / 12))
        pan.delegate = self; pan.cancelsTouchesInView = true
        keys.addGestureRecognizer(pan); swipeGesture = pan
    }

    func row(_ buttons: [KeyButton], inset: CGFloat = 0) {
        let container = UIView()
        let stack = UIStackView(arrangedSubviews: buttons); stack.axis = .horizontal; stack.distribution = .fillEqually; stack.spacing = 5
        stack.translatesAutoresizingMaskIntoConstraints = false; container.addSubview(stack)
        NSLayoutConstraint.activate([stack.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: inset), stack.trailingAnchor.constraint(equalTo: container.trailingAnchor, constant: -inset), stack.topAnchor.constraint(equalTo: container.topAnchor), stack.bottomAnchor.constraint(equalTo: container.bottomAnchor)])
        keys.addArrangedSubview(container)
    }

    /// Small symbol shown on a letter key and offered when it is held, by position so it works for any layout.
    func hint(row: Int, column: Int) -> String? {
        let hints = ["1234567890", "@#$%&*-+=(", "!?'\":;/,"]
        guard hints.indices.contains(row) else { return nil }
        let line = Array(hints[row])
        return line.indices.contains(column) ? String(line[column]) : nil
    }

    func buildLetters() {
        if preferences.numberRow { row(Array("1234567890").map { character in characterKey(String(character)) }) }
        let rows = pack.rows
        let widest = rows.map(\.count).max() ?? 10
        let unit = (view.bounds.width > 0 ? view.bounds.width : 375) / CGFloat(max(widest, 10))
        for (index, letters) in rows.enumerated() {
            var buttons: [KeyButton] = Array(letters).enumerated().map { column, letter in
                let key = KeyButton(title: (shift || capsLock) ? pack.uppercased(String(letter)) : String(letter), hint: hint(row: index, column: column), palette: palette)
                key.letter = letter
                key.onTap = { [weak self] in
                    guard let self else { return }
                    self.feedback(); self.insert((self.shift || self.capsLock) ? self.pack.uppercased(String(letter)) : String(letter))
                }
                let hold = UILongPressGestureRecognizer(target: self, action: #selector(accent(_:)))
                hold.minimumPressDuration = 0.38; key.addGestureRecognizer(hold)
                addPreview(to: key)
                letterButtons.append(key)
                return key
            }
            if index == rows.count - 1 {
                if pack.isCased {
                    let shiftKey = button(capsLock ? "⇪" : "⇧", function: true) { [weak self] in self?.toggleShift() }
                    shiftKey.accessibilityLabel = capsLock ? "Caps lock on" : "Shift"
                    self.shiftKey = shiftKey
                    buttons.insert(shiftKey, at: 0)
                }
                buttons.append(deleteKey())
            }
            let missing = widest - buttons.count
            row(buttons, inset: missing > 0 ? CGFloat(missing) * unit / 2 : 0)
        }
    }

    func characterKey(_ text: String) -> KeyButton {
        let key = button(text) { [weak self] in self?.insert(text) }
        addPreview(to: key)
        return key
    }

    func buildSymbols() {
        let rows = mode == "numbers" ? ["1234567890", "-/:;()$&@\"", ".,?!'"] : ["[]{}#%^*+=", "_\\|~<>€£¥•", ".,?!'"]
        for (i, characters) in rows.enumerated() {
            var buttons = characters.map { char in characterKey(String(char)) }
            if i == 2 {
                buttons.insert(button(mode == "numbers" ? "#+=" : "123", function: true) { [weak self] in
                    guard let self else { return }; self.mode = self.mode == "numbers" ? "symbols" : "numbers"; self.rebuildContent()
                }, at: 0)
                buttons.append(deleteKey())
            }
            row(buttons)
        }
    }

    func buildBottomRow() {
        let stack = UIStackView(); stack.axis = .horizontal; stack.spacing = 5
        let modeKey = button(mode == "letters" ? "123" : "ABC", function: true) { [weak self] in
            guard let self else { return }; self.mode = self.mode == "letters" ? "numbers" : "letters"; self.rebuildContent()
        }
        stack.addArrangedSubview(modeKey)
        var narrowKeys = [modeKey]
        // iPhones with a Home button need an on-keyboard globe; Face ID iPhones show one below the keyboard.
        if needsInputModeSwitchKey {
            let globe = KeyButton(title: "🌐", palette: palette, function: true)
            globe.accessibilityLabel = "Next keyboard"; globe.accessibilityHint = "Hold to select another keyboard"
            globe.addTarget(self, action: #selector(handleInputModeList(from:with:)), for: .allTouchEvents)
            stack.addArrangedSubview(globe); narrowKeys.append(globe)
        }
        let comma = punctuationKey(",", alternates: [",", ";", ":", "-", "_", "(", ")", "/"])
        stack.addArrangedSubview(comma)
        let space = button(pack.name) { [weak self] in self?.space() }
        space.accessibilityLabel = "Space"; space.accessibilityHint = "Drag to move the cursor"
        let cursor = DeliberatePanGestureRecognizer(target: self, action: #selector(moveCursor(_:)))
        cursor.startDistance = 18; space.addGestureRecognizer(cursor)
        stack.addArrangedSubview(space)
        let period = punctuationKey(".", alternates: [".", "?", "!", "'", "\"", "…", "@", "#"])
        stack.addArrangedSubview(period)
        let returnKey = button(searchMode != nil ? "Done" : returnTitle, function: true) { [weak self] in self?.returnPressed() }
        returnKey.accessibilityLabel = "Return"; stack.addArrangedSubview(returnKey)
        for key in narrowKeys + [comma, period] { key.widthAnchor.constraint(equalTo: stack.widthAnchor, multiplier: 0.105).isActive = true }
        returnKey.widthAnchor.constraint(equalTo: stack.widthAnchor, multiplier: 0.16).isActive = true
        keys.addArrangedSubview(stack)
    }

    var returnTitle: String {
        switch textDocumentProxy.returnKeyType ?? .default {
        case .go: return "Go"; case .search: return "Search"; case .send: return "Send"; case .done: return "Done"; case .next: return "Next"; default: return "↵"
        }
    }

    /// A punctuation key: tap for the main character, hold and slide for alternatives.
    func punctuationKey(_ title: String, alternates: [String]) -> KeyButton {
        let key = button(title) { [weak self] in self?.insert(title) }
        key.alternates = alternates
        key.accessibilityHint = "Hold for more punctuation"
        let hold = UILongPressGestureRecognizer(target: self, action: #selector(accent(_:)))
        hold.minimumPressDuration = 0.38; key.addGestureRecognizer(hold)
        addPreview(to: key)
        return key
    }

    func deleteKey() -> KeyButton {
        let key = button("⌫", function: true) { [weak self] in self?.delete() }
        key.accessibilityLabel = "Delete"
        let hold = UILongPressGestureRecognizer(target: self, action: #selector(deleteHeld(_:)))
        hold.minimumPressDuration = 0.35; key.addGestureRecognizer(hold)
        return key
    }

    func returnPressed() {
        if searchMode != nil { submitSearch() } else { insert("\n") }
    }

    func insert(_ text: String) {
        if searchMode != nil { searchInput(text); return }
        crashNotice = false
        collapseToolbar()
        correction = nil; glideChoices = []; lastSpace = 0; freshClip = nil
        textDocumentProxy.insertText(text)
        if shift && !capsLock { shift = false; applyCase() }
        if text.hasSuffix("\n") { updateShift() }
        refreshSuggestions()
    }

    func space() {
        if searchMode != nil { searchInput(" "); return }
        let context = before, word = currentWord
        let now = Date.timeIntervalSinceReferenceDate
        if preferences.doubleSpacePeriod && plainTextField && context.hasSuffix(" ") && now - lastSpace < 0.65,
           let previous = context.dropLast().last, previous.isLetter || previous.isNumber {
            textDocumentProxy.deleteBackward(); textDocumentProxy.insertText(". ")
            correction = nil; lastSpace = 0; updateShift(); refreshSuggestions(); return
        }
        var written = word // what ended up in the text, so a corrected typo is not learned as a habit
        if !word.isEmpty, plainTextField, let expansion = shortcuts[word] {
            replaceCurrentWord(with: expansion)
            textDocumentProxy.insertText(" "); correction = nil
        } else if preferences.autocorrect && textDocumentProxy.autocorrectionType != .no && plainTextField,
                  let replacement = engine.autocorrection(for: word, protectedWords: protectedWords.union(store.learned.keys), supplemental: supplemental) {
            let record = CorrectionRecord(original: word, replacement: replacement, contextBefore: context)
            replaceCurrentWord(with: replacement)
            textDocumentProxy.insertText(" "); correction = record
            written = replacement
        } else {
            correction = nil
            textDocumentProxy.insertText(" ")
            if plainTextField { store.learn(pack.lowercased(word)) }
        }
        if plainTextField && !word.isEmpty {
            let pattern = TextContext.patternContext(in: context)
            store.learnPair(previous: pattern.previous, before: pattern.before, word: pack.lowercased(written))
        }
        scheduleLearningSave()
        glideChoices = []; lastSpace = now; updateShift(); refreshSuggestions()
    }

    func replaceCurrentWord(with text: String) {
        for _ in currentWord { textDocumentProxy.deleteBackward() }
        textDocumentProxy.insertText(text)
    }

    func delete() {
        if searchMode != nil { searchDelete(); return }
        glideChoices = []; lastSpace = 0
        if let correction, correction.canUndo(context: before) {
            for _ in correction.replacement + " " { textDocumentProxy.deleteBackward() }
            textDocumentProxy.insertText(correction.original)
            self.correction = nil
        } else { textDocumentProxy.deleteBackward(); correction = nil }
        updateShift(); refreshSuggestions()
    }

    @objc func deleteHeld(_ gesture: UILongPressGestureRecognizer) {
        guard let key = gesture.view as? KeyButton else { return }
        if gesture.state == .began {
            key.longPressConsumed = true; delete()
            repeatDelete = Timer.scheduledTimer(withTimeInterval: 0.075, repeats: true) { [weak self] _ in self?.delete() }
        } else if gesture.state == .ended || gesture.state == .cancelled || gesture.state == .failed {
            repeatDelete?.invalidate(); repeatDelete = nil
            DispatchQueue.main.async { key.longPressConsumed = false }
        }
    }

    func toggleShift() {
        let now = Date.timeIntervalSinceReferenceDate
        if now - lastShift < 0.3 { capsLock = true; shift = true }
        else if capsLock { capsLock = false; shift = false }
        else { shift.toggle() }
        lastShift = now; applyCase()
    }

    /// Updates letter labels for shift and caps lock in place. Rebuilding every key here would
    /// drop a tap that is already landing on the next key.
    func applyCase() {
        guard panel == nil, mode == "letters", !letterButtons.isEmpty else { rebuildContent(); return }
        let upper = shift || capsLock
        for key in letterButtons {
            guard let letter = key.letter else { continue }
            let title = upper ? pack.uppercased(String(letter)) : String(letter)
            UIView.performWithoutAnimation { key.setTitle(title, for: .normal); key.layoutIfNeeded() }
            key.accessibilityLabel = title
        }
        if let shiftKey {
            UIView.performWithoutAnimation { shiftKey.setTitle(capsLock ? "⇪" : "⇧", for: .normal); shiftKey.layoutIfNeeded() }
            shiftKey.accessibilityLabel = capsLock ? "Caps lock on" : "Shift"
            shiftKey.accessibilityValue = shift ? "On" : nil
        }
    }

    func updateShift(rebuild: Bool = true) {
        guard pack.isCased else { if shift || capsLock { shift = false; capsLock = false }; return }
        guard !capsLock, preferences.autoCapitalization else { return }
        let capitalization = textDocumentProxy.autocapitalizationType ?? .sentences
        let wanted: Bool
        switch capitalization {
        case .none: wanted = false
        case .allCharacters: wanted = true
        case .words: wanted = before.isEmpty || before.last?.isWhitespace == true
        default: wanted = plainTextField && TextContext.shouldCapitalize(after: before)
        }
        if wanted != shift { shift = wanted; if rebuild && panel == nil && mode == "letters" { applyCase() } }
    }

    @objc func moveCursor(_ gesture: UIPanGestureRecognizer) {
        guard searchMode == nil else { return }
        correction = nil; glideChoices = []
        let offset = Int(gesture.translation(in: view).x / 12)
        if offset != 0 { textDocumentProxy.adjustTextPosition(byCharacterOffset: offset); gesture.setTranslation(.zero, in: view) }
        if gesture.state == .ended { updateShift(); refreshSuggestions() }
    }

    func refreshSuggestions() {
        // A hidden copy that finishes loading a dictionary must not rebuild the buttons it freed.
        guard !releasedViews else { return }
        if store.sessionOpen { markActive() }
        if searchMode != nil { showSearchResults(); return }
        guard panel == nil else { return }
        if crashNotice && currentWord.isEmpty {
            setStatus("iOS closed WianTribe last time, so it started in light mode (count in ⚙︎)"); return
        }
        suggestionWork?.cancel(); generation += 1
        if let correction, correction.canUndo(context: before) {
            showSuggestions([(correction.original + " ↶", { [weak self] in self?.delete() })]); return
        }
        if !glideChoices.isEmpty && before.hasSuffix(glideSuffix) {
            showSuggestions(glideChoices.map { word in (word, { [weak self] in self?.chooseGlide(word) }) }); return
        }
        let clipChoice = recentClipChoice()
        guard preferences.predictions && plainTextField else {
            if let clipChoice { showSuggestions([clipChoice]) } else { clear(suggestionBar); setStatus(preferences.language.title) }
            return
        }
        let word = currentWord, context = before, previous = TextContext.previousWord(in: before)
        let pattern = TextContext.patternContext(in: context)
        // A predicted first word of a sentence is shown with its capital letter.
        let capitalize = word.isEmpty && shift && !capsLock && pack.isCased
        let engine = self.engine, learned = store.learned, pairs = store.learnedPairs, supplemental = self.supplemental
        let checkerLanguage = Self.checkerLanguage(for: pack)
        let thisGeneration = generation
        // Emoji for the word being typed, or for the word just finished when the cursor follows a space.
        let emojiWord = word.isEmpty ? (context.last?.isWhitespace == true && context.last != "\n" ? previous : "") : word
        let emojiLanguages = preferences.emojiPredictions ? preferences.activeLanguages.map(\.code) : []
        let recentEmoji = preferences.emojiPredictions ? recentlyUsedEmoji() : []
        let tone = preferences.skinTone
        let work = DispatchWorkItem { [weak self] in autoreleasepool {
            guard let self else { return }
            var native: [String] = []
            // Apple's spelling dictionary adds words for any language installed on the phone.
            if let checkerLanguage, word.count > 1 && word.count < 32 {
                let range = NSRange(location: 0, length: (word as NSString).length)
                native = MemoryMeter.measure(.spellChecker) { () -> [String] in
                    Self.checkerLock.lock(); defer { Self.checkerLock.unlock() }
                    let completions = Self.checker.completions(forPartialWordRange: range, in: word, language: checkerLanguage) ?? []
                    if !completions.isEmpty { return completions }
                    return Self.checker.guesses(forWordRange: range, in: word, language: checkerLanguage) ?? []
                }
            }
            var results = engine.suggestions(for: word, previous: pattern.previous, before: pattern.before, learned: learned, learnedPairs: pairs, supplemental: supplemental + Array(native.prefix(12)))
            if capitalize {
                results = results.map { WordSuggestion(text: TextContext.matchingCase($0.text, to: "A", language: engine.language), score: $0.score, isCorrection: $0.isCorrection, language: $0.language) }
            }
            var emoji: [String] = []
            if !emojiLanguages.isEmpty && !emojiWord.isEmpty {
                let items: [EmojiItem] = MemoryMeter.measure(.emoji) {
                    EmojiCatalog.shared.predictions(for: emojiWord, languages: emojiLanguages, recent: recentEmoji, limit: word.isEmpty ? 3 : 1)
                }
                emoji = items.map { $0.toned(tone) }
            }
            DispatchQueue.main.async {
                guard self.generation == thisGeneration, self.before == context, self.panel == nil, self.searchMode == nil else { return }
                self.currentSuggestions = results
                var choices: [(String, () -> Void)] = results.map { result in (result.text, { [weak self] in self?.chooseSuggestion(result.text, expectedContext: context) }) }
                if !word.isEmpty { choices.insert((word, { [weak self] in self?.chooseSuggestion(word, expectedContext: context) }), at: 0) }
                if word.isEmpty, let clipChoice { choices.insert(clipChoice, at: 0) }
                // Emoji take the last slot while typing a word, or fill the bar right after one.
                let emojiChoices: [(String, () -> Void)] = emoji.map { symbol in (symbol, { [weak self] in self?.chooseEmojiSuggestion(symbol, expectedContext: context) }) }
                if !emojiChoices.isEmpty {
                    choices = word.isEmpty ? Array((choices.prefix(clipChoice == nil ? 0 : 1) + emojiChoices).prefix(3)) : Array(choices.prefix(2)) + emojiChoices
                }
                self.showSuggestions(Array(choices.prefix(3)))
            }
        } }
        suggestionWork = work
        suggestionQueue.asyncAfter(deadline: .now() + 0.04, execute: work)
    }

    /// Apple's spell-checking language for each layout, looked up once rather than on every key press.
    static var checkerLanguages: [String: String] = [:]
    static func checkerLanguage(for pack: LanguagePack) -> String? {
        if let known = checkerLanguages[pack.checker] { return known.isEmpty ? nil : known }
        let available = UITextChecker.availableLanguages
        let base = pack.checker.split(separator: "_").first.map(String.init) ?? pack.checker
        let found = available.contains(pack.checker) ? pack.checker : available.first { $0 == base || $0.hasPrefix(base + "_") }
        checkerLanguages[pack.checker] = found ?? ""
        return found
    }

    func showSuggestions(_ choices: [(String, () -> Void)]) {
        clear(suggestionBar)
        if choices.isEmpty { setStatus(preferences.language.title); return }
        if panel == nil && searchMode == nil { suggestionBar.addArrangedSubview(toolbarToggle()) }
        let row = UIStackView(); row.axis = .horizontal; row.distribution = .fillEqually; row.spacing = 3
        for (text, action) in choices {
            let key = button(text, action: action)
            key.backgroundColor = .clear; key.normalColor = .clear; key.layer.shadowOpacity = 0; key.layer.borderWidth = 0
            key.titleLabel?.font = .systemFont(ofSize: 16, weight: .medium)
            key.setTitleColor(palette.accent, for: .normal)
            row.addArrangedSubview(key)
        }
        suggestionBar.addArrangedSubview(row)
    }

    func chooseSuggestion(_ word: String, expectedContext: String) {
        guard before == expectedContext else { refreshSuggestions(); return }
        replaceCurrentWord(with: word)
        textDocumentProxy.insertText(" ")
        correction = nil; glideChoices = []
        if plainTextField {
            store.learn(pack.lowercased(word))
            // A suggestion the person chose is a stronger sign of their wording than a word typed out.
            let pattern = TextContext.patternContext(in: expectedContext)
            store.learnPair(previous: pattern.previous, before: pattern.before, word: pack.lowercased(word), weight: 2)
            scheduleLearningSave()
        }
        updateShift(); refreshSuggestions()
    }

    /// Types a suggested emoji: after the word being typed ("love ❤️ "), or straight after the last word's space.
    func chooseEmojiSuggestion(_ emoji: String, expectedContext: String) {
        guard before == expectedContext else { refreshSuggestions(); return }
        crashNotice = false; correction = nil; glideChoices = []
        let needsSpace = !(before.last?.isWhitespace ?? true)
        textDocumentProxy.insertText((needsSpace ? " " : "") + emoji + " ")
        useEmoji(emoji)
        updateShift(); refreshSuggestions()
    }

    func setStatus(_ text: String) {
        clear(suggestionBar)
        if panel == nil && searchMode == nil { suggestionBar.addArrangedSubview(toolbarToggle()) }
        let label = UILabel(); label.text = tr(text); label.textColor = palette.accent
        label.font = .systemFont(ofSize: 12, weight: .medium); label.textAlignment = .center
        label.numberOfLines = 2; label.adjustsFontSizeToFitWidth = true
        suggestionBar.addArrangedSubview(label)
    }

    func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
        guard gestureRecognizer === swipeGesture else { return true }
        guard searchMode == nil, preferences.swipeTyping, mode == "letters", plainTextField, !UIAccessibility.isVoiceOverRunning else { return false }
        let point = gestureRecognizer.location(in: keys)
        return letterButtons.contains { $0.convert($0.bounds, to: keys).contains(point) }
    }

    @objc func glide(_ gesture: UIPanGestureRecognizer) {
        let location = gesture.location(in: content)
        if gesture.state == .began {
            removeAccentPopup(); correction = nil; glideChoices = []
            let translation = gesture.translation(in: content)
            glidePath = [GlidePoint(x: Double(location.x - translation.x), y: Double(location.y - translation.y))]
            glideContext = before; glideShift = shift || capsLock
        }
        if gesture.state == .began || gesture.state == .changed {
            glidePath.append(GlidePoint(x: Double(location.x), y: Double(location.y)))
            if glidePath.count > 500 { glidePath = decoder.resample(glidePath, count: 250) }
            let path = UIBezierPath()
            for (i, point) in glidePath.enumerated() {
                let cg = CGPoint(x: point.x, y: point.y)
                if i == 0 { path.move(to: cg) } else { path.addLine(to: cg) }
            }
            glideLayer.path = path.cgPath
        }
        if gesture.state == .ended {
            glideLayer.path = nil
            guard before == glideContext else { return }
            var centers: [Character: GlidePoint] = [:]
            for key in letterButtons {
                let frame = key.convert(key.bounds, to: content)
                if let letter = key.letter { centers[letter] = GlidePoint(x: Double(frame.midX), y: Double(frame.midY)) }
            }
            let width = Double(letterButtons.first?.bounds.width ?? 32)
            let starts = decoder.startLetters(path: glidePath, centers: centers, keyWidth: width)
            let choices = decoder.decode(path: glidePath, centers: centers, words: engine.glideWords(startingWith: starts), keyWidth: width)
            guard !choices.isEmpty else { setStatus("Swipe a little more slowly, or tap to type"); return }
            glideChoices = choices.map { capsLock ? pack.uppercased($0.word) : (glideShift ? pack.uppercased(String($0.word.prefix(1))) + $0.word.dropFirst() : $0.word) }
            let prefix = !before.isEmpty && before.last?.isWhitespace == false ? " " : ""
            glideInserted = glideChoices[0]
            collapseToolbar()
            textDocumentProxy.insertText(prefix + glideInserted + " ")
            glideSuffix = String(before.suffix(64))
            if glideSuffix.isEmpty { glideChoices = [] }
            if !capsLock { shift = false }
            applyCase(); refreshSuggestions()
        } else if gesture.state == .cancelled || gesture.state == .failed { glideLayer.path = nil }
    }

    func chooseGlide(_ word: String) {
        guard before.hasSuffix(glideSuffix) else { glideChoices = []; refreshSuggestions(); return }
        for _ in glideInserted + " " { textDocumentProxy.deleteBackward() }
        textDocumentProxy.insertText(word + " ")
        glideInserted = word; glideSuffix = String(before.suffix(64)); refreshSuggestions()
    }

    func accents(for key: KeyButton, letter: Character) -> [String] {
        var values = [String(letter)] + (pack.alternates[String(letter)] ?? [])
        if (shift || capsLock) { values = values.map { pack.uppercased($0) } }
        if let symbol = key.hintText { values.append(symbol) }
        return values
    }

    @objc func accent(_ gesture: UILongPressGestureRecognizer) {
        guard let key = gesture.view as? KeyButton, key.letter != nil || !key.alternates.isEmpty else { return }
        let letter: Character = key.letter ?? " "
        if gesture.state == .began {
            key.longPressConsumed = true; hideKeyPreview()
            accentValues = key.alternates.isEmpty ? accents(for: key, letter: letter) : key.alternates
            accentSelection = min(1, accentValues.count - 1)
            let popup = UIStackView(); popup.axis = .horizontal; popup.distribution = .fillEqually; popup.spacing = 2
            popup.backgroundColor = palette.function; popup.layer.cornerRadius = 8; popup.clipsToBounds = true
            let width = min(content.bounds.width - 8, CGFloat(accentValues.count) * 32)
            let frame = key.convert(key.bounds, to: view)
            popup.frame = CGRect(x: min(max(4, frame.midX - width / 2), view.bounds.width - width - 4), y: max(0, frame.minY - 46), width: width, height: 40)
            for value in accentValues {
                let label = UILabel(); label.text = value; label.textAlignment = .center; label.textColor = palette.text
                label.font = .systemFont(ofSize: 20); popup.addArrangedSubview(label)
            }
            view.addSubview(popup); accentPopup = popup; highlightAccent()
        } else if gesture.state == .changed, let popup = accentPopup {
            let x = gesture.location(in: popup).x
            accentSelection = min(accentValues.count - 1, max(0, Int(x / (popup.bounds.width / CGFloat(accentValues.count)))))
            highlightAccent()
        } else if gesture.state == .ended {
            let chosen = accentValues.indices.contains(accentSelection) ? accentValues[accentSelection] : String(letter)
            removeAccentPopup(); insert(chosen)
            DispatchQueue.main.async { key.longPressConsumed = false }
        } else if gesture.state == .cancelled || gesture.state == .failed { removeAccentPopup(); key.longPressConsumed = false }
    }

    func highlightAccent() {
        for (i, label) in (accentPopup?.arrangedSubviews ?? []).enumerated() {
            label.backgroundColor = i == accentSelection ? palette.accent.withAlphaComponent(0.3) : .clear
        }
    }
    func removeAccentPopup() { accentPopup?.removeFromSuperview(); accentPopup = nil }

    func note(_ text: String, in stack: UIStackView) {
        let label = UILabel(); label.text = tr(text); label.textColor = palette.text.withAlphaComponent(0.8)
        label.font = .systemFont(ofSize: 12); label.numberOfLines = 0; stack.addArrangedSubview(label)
    }
    func panelButton(_ title: String, in stack: UIStackView, action: @escaping () -> Void) {
        let key = button(title, action: action); key.heightAnchor.constraint(equalToConstant: 36).isActive = true
        key.titleLabel?.font = .systemFont(ofSize: 14, weight: .medium); stack.addArrangedSubview(key)
    }

    func buildLanguages(_ stack: UIStackView) {
        note("Tap a language to type in it. Use ＋ to add it to your languages; the language key switches between them. Up to 6.", in: stack)
        panelButton("\(preferences.multilingual ? "✓ " : "○ ")Multilingual typing (suggest from all my languages)", in: stack) { [weak self] in
            guard let self else { return }; self.preferences.multilingual.toggle(); self.savePreferences()
        }
        let enabled = preferences.activeLanguages
        let ordered = enabled.map(\.pack) + LanguageCatalog.all.filter { pack in !enabled.contains { $0.code == pack.code } }
            .sorted { $0.englishName < $1.englishName }
        for pack in ordered {
            let isOn = enabled.contains { $0.code == pack.code }
            let line = UIStackView(); line.axis = .horizontal; line.spacing = 5
            let current = pack.code == preferences.language.code
            let title = (current ? "● " : "") + pack.name + (pack.name == pack.englishName ? "" : " · \(pack.englishName)") + (pack.hasDictionary ? "" : " (layout only)")
            let choose = button(title) { [weak self] in
                guard let self else { return }
                let language = KeyboardLanguage(pack.code)
                if !self.preferences.languages.contains(language) { self.preferences.languages = Array((self.preferences.activeLanguages + [language]).suffix(6)) }
                self.preferences.language = language
                self.correction = nil; self.glideChoices = []
                self.savePreferences(); self.showPanel(nil)
            }
            choose.titleLabel?.font = .systemFont(ofSize: 14, weight: current ? .semibold : .regular)
            choose.contentHorizontalAlignment = .leading
            let toggle = button(isOn ? "✓" : "＋", function: true) { [weak self] in
                guard let self else { return }
                let language = KeyboardLanguage(pack.code)
                var list = self.preferences.activeLanguages
                if isOn {
                    guard language != self.preferences.language else { self.setStatus("This is the language you're typing in"); return }
                    list.removeAll { $0 == language }
                } else {
                    guard list.count < 6 else { self.setStatus("Remove a language first (up to 6)"); return }
                    list.append(language)
                }
                self.preferences.languages = list
                self.savePreferences(); self.rebuildContent()
            }
            toggle.accessibilityLabel = isOn ? "Remove \(pack.englishName)" : "Add \(pack.englishName)"
            toggle.widthAnchor.constraint(equalToConstant: 44).isActive = true
            line.addArrangedSubview(choose); line.addArrangedSubview(toggle)
            line.heightAnchor.constraint(equalToConstant: 36).isActive = true
            stack.addArrangedSubview(line)
        }
        note("Word lists: wordfreq by Robyn Speer, CC BY-SA 4.0. Yorùbá and Pidgin lists by WianTribe.", in: stack)
    }

    func buildSettings(_ stack: UIStackView) {
        if writingUndo != nil {
            panelButton("Undo last AI replacement", in: stack) { [weak self] in
                Task { @MainActor [weak self] in await self?.undoWritingReplacement() }
            }
        }
        let closes = store.unexpectedCloses
        let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "?"
        let build = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "?"
        let screens = store.memoryWarningScreens.sorted { $0.value > $1.value }.map { "\($0.key) \($0.value)" }.joined(separator: ", ")
        let lowest = store.lowestMemoryHeadroomMB.map { "\($0) MB" } ?? "none yet"
        let memoryLine = "\nMemory left before iOS limit: \(Self.memoryHeadroomMB) MB (lowest at a warning: \(lowest))"
        let screenLine = "\nWarnings by screen: \(screens.isEmpty ? "none yet" : screens)"
        store.recordMemoryPeaks(MemoryMeter.peaksByScreen)
        let peaks = store.memoryPeakScreens.sorted { $0.value > $1.value }.map { "\($0.key) \($0.value) MB" }.joined(separator: ", ")
        let peakLine = "\nHighest memory by screen: \(peaks.isEmpty ? "none yet" : peaks)"
        let restartNote = closes > 0 ? (store.lastRestartNote.map { " · before the last one: \($0)" } ?? "") : ""
        let summary = "WianTribe \(version) (build \(build)) · iOS \(UIDevice.current.systemVersion)\nMemory warnings reported by iOS: \(store.memoryWarnings)\nUnconfirmed session restarts: \(closes) (not a verified crash count)\(restartNote)\nLanguages: \(preferences.activeLanguages.map(\.code).joined(separator: ", "))\nActive dictionaries: \(engine.lexicons.count)"
        let nowLine = "\nMemory now: " + Self.memoryReport()
        let lowestLine = store.lowestMemoryDetail.map { $0.isEmpty ? "" : "\nAt the lowest warning: " + $0 } ?? ""
        let lastLine = store.lastMemoryDetail.map { $0.isEmpty ? "" : "\nAt the last warning: " + $0 } ?? ""
        let diagnostic = summary + memoryLine + screenLine + peakLine + nowLine + lowestLine + lastLine
        note(diagnostic, in: stack)
        panelButton("Copy diagnostic details", in: stack) { [weak self] in self?.copyToClipboard(diagnostic) }
        if closes > 0 || store.memoryWarnings > 0 || !store.memoryPeakScreens.isEmpty {
            panelButton("Reset health counter", in: stack) { [weak self] in
                MemoryMeter.resetScreenPeaks(); self?.store.resetHealthCounters(); self?.rebuildContent()
            }
        }
        note("Changes here apply immediately. Basic typing works without Full Access.", in: stack)
        panelButton("Languages: \(preferences.activeLanguages.map(\.shortTitle).joined(separator: " · "))", in: stack) { [weak self] in self?.showPanel("languages") }
        for theme in KeyboardTheme.allCases {
            panelButton("\(preferences.theme == theme ? "✓ " : "")\(theme.title)", in: stack) { [weak self] in self?.preferences.theme = theme; self?.savePreferences() }
        }
        panelButton("AI: \(preferences.aiEngine.title)", in: stack) { [weak self] in
            guard let self else { return }
            self.preferences.aiEngine = self.preferences.aiEngine == .auto ? .service : .auto
            self.savePreferences()
        }
        panelButton("Accent colour: \(preferences.accent.title)", in: stack) { [weak self] in
            guard let self else { return }
            let all = KeyAccent.allCases
            self.preferences.accent = all[((all.firstIndex(of: self.preferences.accent) ?? 0) + 1) % all.count]
            self.savePreferences()
        }
        for (title, keyPath) in [("Key sounds", \KeyboardPreferences.keySounds), ("Key pop-up preview", \KeyboardPreferences.keyPreview), ("Key outlines", \KeyboardPreferences.keyBorders), ("Number row", \KeyboardPreferences.numberRow), ("Autocorrect", \KeyboardPreferences.autocorrect), ("Suggestions", \KeyboardPreferences.predictions), ("Emoji suggestions", \KeyboardPreferences.emojiPredictions), ("Swipe typing", \KeyboardPreferences.swipeTyping), ("Auto capitals", \KeyboardPreferences.autoCapitalization), ("Double-space period", \KeyboardPreferences.doubleSpacePeriod), ("Haptic feedback", \KeyboardPreferences.haptics), ("Private typing (pause capture and learning)", \KeyboardPreferences.privateMode), ("Clipboard history", \KeyboardPreferences.clipboardHistory), ("Learn my words locally", \KeyboardPreferences.learnWords)] {
            panelButton("\(preferences[keyPath: keyPath] ? "✓ " : "○ ")\(title)", in: stack) { [weak self] in
                guard let self else { return }; self.preferences[keyPath: keyPath].toggle(); self.savePreferences()
            }
        }
        panelButton("Keep recent clips: \(preferences.clipboardDays) day\(preferences.clipboardDays == 1 ? "" : "s")", in: stack) { [weak self] in
            guard let self else { return }
            let options = ClipboardHistory.dayOptions
            self.preferences.clipboardDays = options[((options.firstIndex(of: self.preferences.clipboardDays) ?? 0) + 1) % options.count]
            self.savePreferences()
        }
        for hand in HandMode.allCases {
            panelButton("\(preferences.handMode == hand ? "✓ " : "")\(hand.title)", in: stack) { [weak self] in self?.preferences.handMode = hand; self?.savePreferences() }
        }
        for height in KeyboardPreferences.heights {
            panelButton("\(preferences.height == height ? "✓ " : "")Height: \(Int(height))", in: stack) { [weak self] in self?.preferences.height = height; self?.savePreferences() }
        }
        panelButton("Clear learned words", in: stack) { [weak self] in self?.store.clearLearnedWords(); self?.setStatus("Learned words cleared") }
        note(store.isShared ? "Settings and phrases are shared with the app." : (store.hasGroup ? "Full Access is off. Clearing history hides it here; use the companion app to clear shared history on every extension." : "This build keeps app and keyboard data separate. Clear each store separately."), in: stack)
    }

    // MARK: Clipboard history

    func startClipboardWatch() {
        clipboardTimer?.invalidate(); clipboardTimer = nil
        guard preferences.clipboardHistory, !preferences.privateMode, hasFullAccess else { return }
        checkClipboard()
        // iOS gives keyboards no clipboard notification, so check the change count while the keyboard is on screen.
        let timer = Timer(timeInterval: 1, repeats: true) { [weak self] _ in self?.checkClipboard() }
        RunLoop.main.add(timer, forMode: .common)
        clipboardTimer = timer
    }

    func checkClipboard() {
        guard preferences.clipboardHistory, !preferences.privateMode, hasFullAccess else { return }
        let pasteboard = UIPasteboard.general
        let count = pasteboard.changeCount
        guard count != store.lastChangeCount else { return }
        guard pasteboard.hasStrings else { store.lastChangeCount = count; return }
        guard let text = pasteboard.string else {
            // A keyboard can't show iOS's "Allow Paste?" prompt, so with the default "Ask" setting iOS
            // returns no text. Stop polling, explain the fix, and try again next time the keyboard opens.
            clipboardTimer?.invalidate(); clipboardTimer = nil
            if !clipboardBlocked {
                clipboardBlocked = true
                collapseToolbar()
                if panel == "clips" { rebuildContent() } else if panel == nil { refreshSuggestions() }
            }
            return
        }
        clipboardBlocked = false
        store.lastChangeCount = count
        store.clipboardWorked = true
        // Only text is kept. Password managers mark their copies, and those are skipped.
        guard ClipboardHistory.shouldCapture(text, types: pasteboard.types) else { return }
        if let data = text.data(using: .utf8), (try? JSONDecoder().decode(WritingConnection.self, from: data)) != nil { return }
        store.capture(text)
        freshClip = (text, Date())
        collapseToolbar() // Show the "just copied" chip, like Android's clipboard suggestion.
        if panel == "clips" { rebuildContent() } else if panel == nil { refreshSuggestions() }
    }

    /// A "just copied" chip for the suggestion bar, shown for two minutes or until typing starts.
    func recentClipChoice() -> (String, () -> Void)? {
        if clipboardBlocked && currentWord.isEmpty {
            return ("📋 Allow clipboard access", { [weak self] in self?.showPanel("clips") })
        }
        guard let clip = freshClip, Date().timeIntervalSince(clip.date) < 120, currentWord.isEmpty else { return nil }
        return ("📋 " + ClipboardHistory.preview(clip.text, length: 18), { [weak self] in
            self?.freshClip = nil; self?.insert(clip.text)
        })
    }

    func copyToClipboard(_ text: String) {
        guard hasFullAccess else { setStatus("Copying needs Allow Full Access in Settings"); return }
        UIPasteboard.general.string = text
        store.lastChangeCount = UIPasteboard.general.changeCount
        if preferences.clipboardHistory { store.capture(text) }
        if panel == "clips" { rebuildContent() }
        setStatus("Copied. Paste it anywhere")
    }

    func buildClipboard(_ stack: UIStackView) {
        panelButton(clipQuery.isEmpty ? "Search clipboard" : "Search: \(clipQuery)", in: stack) { [weak self] in self?.enterSearch(.clips) }
        if !clipQuery.isEmpty { panelButton("Clear search", in: stack) { [weak self] in self?.clipQuery = ""; self?.rebuildContent() } }
        if !hasFullAccess {
            note("To keep what you copy in other apps, turn on Allow Full Access: Settings → General → Keyboard → Keyboards → WianTribe Keyboard. You can still save selected text below.", in: stack)
        } else if !preferences.clipboardHistory {
            note("Clipboard history keeps the last \(ClipboardHistory.maxRecent) things you copy, so you can paste them anywhere. It stays on this iPhone, and copies from password managers are skipped.", in: stack)
            panelButton("Turn on clipboard history", in: stack) { [weak self] in
                guard let self else { return }
                self.preferences.clipboardHistory = true
                self.store.lastChangeCount = -1 // Include what is already on the clipboard.
                self.savePreferences(); self.showPanel("clips")
            }
        } else if clipboardBlocked || !store.clipboardWorked {
            note(clipboardBlocked
                 ? "⚠️ iOS is blocking the clipboard. Open Settings → Apps → WianTribe Keyboard → Paste from Other Apps and choose Allow. (If you don't see it, open the WianTribe app → Tools → Clipboard → Test clipboard access first.)"
                 : "Copy some text in any app, then come back. If nothing appears, open Settings → Apps → WianTribe Keyboard → Paste from Other Apps and choose Allow.", in: stack)
            panelButton("Check the clipboard again", in: stack) { [weak self] in
                guard let self else { return }
                self.clipboardBlocked = false
                self.store.lastChangeCount = -1
                self.startClipboardWatch()
                if !self.clipboardBlocked { self.rebuildContent() }
                self.setStatus(self.clipboardBlocked ? "Still blocked. Check Paste from Other Apps" : (self.store.clipboardWorked ? "Clipboard access works" : "Nothing new on the clipboard yet"))
            }
        }
        let actions = UIStackView(); actions.axis = .horizontal; actions.distribution = .fillEqually; actions.spacing = 5
        let copy = button("Copy selected") { [weak self] in
            guard let self else { return }
            guard let selected = self.textDocumentProxy.selectedText, !selected.isEmpty else { self.setStatus("Select text in your message first"); return }
            self.useWholeSelection(selected) { self.copyToClipboard($0) }
        }
        let save = button("Pin selected") { [weak self] in
            guard let self else { return }
            guard let selected = self.textDocumentProxy.selectedText, !selected.isEmpty else { self.setStatus("Select text in your message first"); return }
            self.useWholeSelection(selected) { text in self.store.addPhrase(text); self.rebuildContent(); self.setStatus("Pinned on this device") }
        }
        let clearRecent = button("Clear recent") { [weak self] in
            self?.store.clearRecentClips(); self?.freshClip = nil; self?.rebuildContent(); self?.setStatus("Recent clips cleared. Pinned items kept")
        }
        for key in [copy, save, clearRecent] { key.titleLabel?.font = .systemFont(ofSize: 13, weight: .medium); actions.addArrangedSubview(key) }
        actions.heightAnchor.constraint(equalToConstant: 34).isActive = true
        stack.addArrangedSubview(actions)

        if store.hasGroup {
            note("Tip: save copies without opening the keyboard: double-tap the back of your iPhone (Back Tap), or Share → Save to WianTribe. Set it up in the WianTribe app → Tools → Clipboard.", in: stack)
        }
        let items = ClipboardHistory.ordered(store.phrases).filter { clipQuery.isEmpty || $0.text.localizedCaseInsensitiveContains(clipQuery) }
        if items.isEmpty {
            note(preferences.clipboardHistory && hasFullAccess ? "Copy something in any app, then come back to this keyboard. It will appear here." : "Pinned text will appear here. You can paste it while offline.", in: stack)
            return
        }
        var row: UIStackView?
        for (index, item) in items.enumerated() {
            if index % 2 == 0 {
                let next = UIStackView(); next.axis = .horizontal; next.distribution = .fillEqually; next.spacing = 6
                stack.addArrangedSubview(next); row = next
            }
            row?.addArrangedSubview(clipCard(item))
        }
        if items.count % 2 == 1 { row?.addArrangedSubview(UIView()) } // Keep the last card half width.
    }

    func clipCard(_ item: SavedPhrase) -> UIView {
        let card = UIStackView(); card.axis = .vertical
        card.backgroundColor = palette.key; card.layer.cornerRadius = 8; card.layer.cornerCurve = .continuous; card.clipsToBounds = true
        let body = button((item.pinned ? "📌 " : "") + String(item.text.prefix(160))) { [weak self] in
            self?.insert(item.text); self?.showPanel(nil)
        }
        body.titleLabel?.font = .systemFont(ofSize: 13)
        body.titleLabel?.adjustsFontSizeToFitWidth = false
        body.titleLabel?.numberOfLines = 3; body.titleLabel?.lineBreakMode = .byTruncatingTail
        body.titleLabel?.textAlignment = .natural
        body.contentHorizontalAlignment = .leading; body.contentVerticalAlignment = .top
        body.contentEdgeInsets = UIEdgeInsets(top: 6, left: 8, bottom: 4, right: 6)
        body.layer.cornerRadius = 0; body.layer.shadowOpacity = 0
        body.accessibilityLabel = (item.pinned ? "Pinned: " : "") + String(item.text.prefix(120))
        body.accessibilityHint = "Pastes this text"
        body.heightAnchor.constraint(equalToConstant: 62).isActive = true

        let controls = UIStackView(); controls.axis = .horizontal; controls.distribution = .fillEqually; controls.spacing = 1
        let pin = button(item.pinned ? "Unpin" : "Pin", function: true) { [weak self] in
            guard let self else { return }
            var items = self.store.phrases
            if let i = items.firstIndex(where: { $0.id == item.id }) { items[i].pinned.toggle(); self.store.phrases = items }
            self.rebuildContent()
        }
        let copy = button("Copy", function: true) { [weak self] in self?.copyToClipboard(item.text) }
        let delete = button("✕", function: true) { [weak self] in
            self?.store.phrases.removeAll { $0.id == item.id }; self?.rebuildContent()
        }
        delete.accessibilityLabel = "Delete"
        for key in [pin, copy, delete] {
            key.titleLabel?.font = .systemFont(ofSize: 12, weight: .medium)
            key.layer.cornerRadius = 0; key.layer.shadowOpacity = 0
            controls.addArrangedSubview(key)
        }
        controls.heightAnchor.constraint(equalToConstant: 26).isActive = true
        card.addArrangedSubview(body); card.addArrangedSubview(controls)
        return card
    }

    func buildServiceRows(_ stack: UIStackView) {
        if ConnectionVault.load() == nil {
            note("Open WianTribe → Tools → AI account and sign in with Apple. Your keyboard connects automatically. Allow Full Access is required for online AI.", in: stack)
        } else {
            note("WianTribe AI is connected. Manage your account or sign out in WianTribe → Tools → AI account.", in: stack)
        }
        note("Voice typing: use Apple's dictation button below the keyboard, or the companion app's Voice editor.", in: stack)
    }
}
