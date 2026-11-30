// Limpet: remembers where your windows sit for each set of displays and puts
// them back when the displays change, an app launches, or the Mac wakes.
//
// Everything goes through the public Accessibility API (AXUIElement).

import ApplicationServices
import Cocoa
import ServiceManagement

// MARK: - Logging

enum Log {
    static let url = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Logs/Limpet.log")
    private static let lock = NSLock()
    private static let stamp = ISO8601DateFormatter()
    static var echo = false

    static func write(_ message: String) {
        lock.lock()
        defer { lock.unlock() }
        if echo { print(message) }
        let line = Data("\(stamp.string(from: Date())) \(message)\n".utf8)
        if let handle = try? FileHandle(forWritingTo: url) {
            handle.seekToEndOfFile()
            handle.write(line)
            try? handle.close()
        } else {
            try? line.write(to: url)
        }
    }
}

// MARK: - Displays

struct DisplayInfo: Codable, Equatable {
    var vendor: UInt32
    var model: UInt32
    var serial: UInt32
    var bounds: CGRect

    var key: String {
        "\(vendor)-\(model)-\(serial)@\(Int(bounds.minX)),\(Int(bounds.minY)),\(Int(bounds.width))x\(Int(bounds.height))"
    }
}

/// The active displays, in a stable order. Bounds are in the same global
/// top-left coordinate space the Accessibility API uses for window frames.
func currentDisplays() -> [DisplayInfo] {
    var count: UInt32 = 0
    CGGetActiveDisplayList(0, nil, &count)
    var ids = [CGDirectDisplayID](repeating: 0, count: Int(count))
    CGGetActiveDisplayList(count, &ids, &count)
    return ids.prefix(Int(count)).map {
        DisplayInfo(
            vendor: CGDisplayVendorNumber($0),
            model: CGDisplayModelNumber($0),
            serial: CGDisplaySerialNumber($0),
            bounds: CGDisplayBounds($0))
    }.sorted { $0.key < $1.key }
}

/// One string per arrangement: same monitors in a different arrangement is a
/// different layout, because window frames are global coordinates.
func configKey(_ displays: [DisplayInfo]) -> String {
    displays.map(\.key).joined(separator: "|")
}

func describe(_ displays: [DisplayInfo]) -> String {
    let sizes = displays.map { "\(Int($0.bounds.width)) × \(Int($0.bounds.height))" }
    return "\(displays.count) display\(displays.count == 1 ? "" : "s") (\(sizes.joined(separator: ", ")))"
}

// MARK: - Accessibility helpers

func axValue(_ element: AXUIElement, _ attribute: String) -> CFTypeRef? {
    var value: CFTypeRef?
    guard AXUIElementCopyAttributeValue(element, attribute as CFString, &value) == .success else { return nil }
    return value
}

func axString(_ element: AXUIElement, _ attribute: String) -> String? {
    axValue(element, attribute) as? String
}

func axBool(_ element: AXUIElement, _ attribute: String) -> Bool? {
    (axValue(element, attribute) as? NSNumber)?.boolValue
}

func axElements(_ element: AXUIElement, _ attribute: String) -> [AXUIElement] {
    (axValue(element, attribute) as? [AXUIElement]) ?? []
}

func axPoint(_ element: AXUIElement, _ attribute: String) -> CGPoint? {
    guard let raw = axValue(element, attribute), CFGetTypeID(raw) == AXValueGetTypeID() else { return nil }
    var point = CGPoint.zero
    return AXValueGetValue(raw as! AXValue, .cgPoint, &point) ? point : nil
}

func axSize(_ element: AXUIElement, _ attribute: String) -> CGSize? {
    guard let raw = axValue(element, attribute), CFGetTypeID(raw) == AXValueGetTypeID() else { return nil }
    var size = CGSize.zero
    return AXValueGetValue(raw as! AXValue, .cgSize, &size) ? size : nil
}

@discardableResult
func axSetPosition(_ element: AXUIElement, _ point: CGPoint) -> Bool {
    var point = point
    guard let value = AXValueCreate(.cgPoint, &point) else { return false }
    return AXUIElementSetAttributeValue(element, kAXPositionAttribute as CFString, value) == .success
}

@discardableResult
func axSetSize(_ element: AXUIElement, _ size: CGSize) -> Bool {
    var size = size
    guard let value = AXValueCreate(.cgSize, &size) else { return false }
    return AXUIElementSetAttributeValue(element, kAXSizeAttribute as CFString, value) == .success
}

// MARK: - Model

struct SavedWindow: Codable, Equatable {
    var title: String
    var subrole: String
    /// Roles of the window's direct children: a cheap fingerprint that tells
    /// window kinds apart when the title has changed.
    var childRoles: [String]
    var document: String?
    var frame: CGRect
}

struct SavedApp: Codable, Equatable {
    var name: String
    var windows: [SavedWindow]
}

struct Layout: Codable {
    var displays: [DisplayInfo]
    var apps: [String: SavedApp]
    var savedAt: Date

    var windowCount: Int { apps.values.reduce(0) { $0 + $1.windows.count } }
}

struct Target {
    let pid: pid_t
    let bundleID: String
    let name: String
}

struct LiveWindow {
    let element: AXUIElement
    let info: SavedWindow
}

/// System processes that own no windows worth moving.
let neverTouch: Set<String> = [
    "com.apple.dock", "com.apple.systemuiserver", "com.apple.notificationcenterui",
    "com.apple.controlcenter", "com.apple.Spotlight", "com.apple.loginwindow",
]

/// Call on the main thread.
func runningTargets(only bundleID: String? = nil) -> [Target] {
    let own = Bundle.main.bundleIdentifier
    return NSWorkspace.shared.runningApplications.compactMap { app in
        guard app.activationPolicy == .regular, let id = app.bundleIdentifier,
              id != own, !neverTouch.contains(id), bundleID == nil || bundleID == id
        else { return nil }
        return Target(pid: app.processIdentifier, bundleID: id, name: app.localizedName ?? id)
    }
}

/// The app's ordinary windows. Minimised and full-screen windows are skipped:
/// neither has a frame worth saving or restoring.
func liveWindows(pid: pid_t) -> [LiveWindow] {
    let app = AXUIElementCreateApplication(pid)
    AXUIElementSetMessagingTimeout(app, 2.0)
    return axElements(app, kAXWindowsAttribute).compactMap { window in
        let subrole = axString(window, kAXSubroleAttribute) ?? ""
        guard subrole == "AXStandardWindow" || subrole == "AXDialog" else { return nil }
        if axBool(window, kAXMinimizedAttribute) == true { return nil }
        if axBool(window, "AXFullScreen") == true { return nil }
        guard let origin = axPoint(window, kAXPositionAttribute),
              let size = axSize(window, kAXSizeAttribute),
              size.width >= 50, size.height >= 50
        else { return nil }
        let roles = axElements(window, kAXChildrenAttribute).prefix(40)
            .map { axString($0, kAXRoleAttribute) ?? "?" }
        return LiveWindow(
            element: window,
            info: SavedWindow(
                title: axString(window, kAXTitleAttribute) ?? "",
                subrole: subrole,
                childRoles: Array(roles),
                document: axString(window, kAXDocumentAttribute),
                frame: CGRect(origin: origin, size: size)))
    }
}

// MARK: - Matching

func matchScore(_ saved: SavedWindow, _ live: SavedWindow) -> Int {
    var score = 0
    if saved.subrole == live.subrole { score += 20 }
    if !saved.title.isEmpty, saved.title == live.title { score += 100 }
    if let document = saved.document, !document.isEmpty, document == live.document { score += 60 }
    if saved.childRoles == live.childRoles { score += 20 }
    if saved.frame.size == live.frame.size { score += 5 }
    if saved.frame == live.frame { score += 5 }
    return score
}

/// Best pairs first; each saved and each live window is used once. A pair
/// needs at least a matching subrole, so a dialog never takes a main window's
/// frame. Returns (saved index, live index).
func matchWindows(saved: [SavedWindow], live: [SavedWindow]) -> [(Int, Int)] {
    var candidates: [(score: Int, saved: Int, live: Int)] = []
    for (s, savedWindow) in saved.enumerated() {
        for (l, liveWindow) in live.enumerated() {
            let score = matchScore(savedWindow, liveWindow)
            if score >= 20 { candidates.append((score, s, l)) }
        }
    }
    candidates.sort { ($0.score, -$0.saved, -$0.live) > ($1.score, -$1.saved, -$1.live) }
    var usedSaved = Set<Int>(), usedLive = Set<Int>(), pairs: [(Int, Int)] = []
    for candidate in candidates where !usedSaved.contains(candidate.saved) && !usedLive.contains(candidate.live) {
        usedSaved.insert(candidate.saved)
        usedLive.insert(candidate.live)
        pairs.append((candidate.saved, candidate.live))
    }
    return pairs
}

func nearlyEqual(_ a: CGRect, _ b: CGRect) -> Bool {
    abs(a.minX - b.minX) <= 1 && abs(a.minY - b.minY) <= 1
        && abs(a.width - b.width) <= 1 && abs(a.height - b.height) <= 1
}

// MARK: - Engine

struct StoreResult {
    var apps = 0
    var windows = 0
}

struct RestoreResult {
    var hadLayout = true
    var moved = 0
    var inPlace = 0
    var failed = 0
}

final class Engine {
    static let shared = Engine()

    /// All Accessibility work happens here so a slow app never blocks the menu.
    let queue = DispatchQueue(label: "limpet.engine")

    private let lock = NSLock()
    private let directory = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Application Support/Limpet")
    private var file: URL { directory.appendingPathComponent("layouts.json") }

    private init() {}

    /// Read from disk every time, so the menu-bar app and the command line
    /// never work from a stale copy of each other's saves.
    private func load() -> [String: Layout] {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        guard let data = try? Data(contentsOf: file),
              let decoded = try? decoder.decode([String: Layout].self, from: data)
        else { return [:] }
        return decoded
    }

    func layout(for displays: [DisplayInfo]) -> Layout? {
        lock.lock()
        defer { lock.unlock() }
        return load()[configKey(displays)]
    }

    private func persist(_ layouts: [String: Layout], backup: Bool) {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            if backup, FileManager.default.fileExists(atPath: file.path) {
                let previous = directory.appendingPathComponent("layouts.previous.json")
                try? FileManager.default.removeItem(at: previous)
                try? FileManager.default.copyItem(at: file, to: previous)
            }
            try encoder.encode(layouts).write(to: file, options: .atomic)
        } catch {
            Log.write("Could not write layouts: \(error.localizedDescription)")
        }
    }

    /// Reads the current windows of the given apps. Slow (one Accessibility
    /// round trip per app), so call it on `queue`.
    func capture(targets: [Target]) -> [String: SavedApp] {
        var captured: [String: SavedApp] = [:]
        for target in targets {
            let windows = liveWindows(pid: target.pid).map(\.info)
            guard !windows.isEmpty else { continue }
            captured[target.bundleID, default: SavedApp(name: target.name, windows: [])].windows += windows
        }
        return captured
    }

    /// Writes captured windows into the layout for this display set. Apps that
    /// were not captured (not running, or no open windows) keep what was saved
    /// for them before. Returns false when nothing differed from what is saved.
    @discardableResult
    func commit(displays: [DisplayInfo], captured: [String: SavedApp], backup: Bool) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        var layouts = load()
        let existing = layouts[configKey(displays)]
        if let existing, captured.allSatisfy({ existing.apps[$0.key] == $0.value }) { return false }
        var layout = existing ?? Layout(displays: displays, apps: [:], savedAt: Date())
        layout.displays = displays
        layout.savedAt = Date()
        layout.apps.merge(captured) { _, new in new }
        layouts[configKey(displays)] = layout
        persist(layouts, backup: backup)
        return true
    }

    /// A manual save: capture and commit in one step.
    func store(displays: [DisplayInfo], targets: [Target]) -> StoreResult {
        let captured = capture(targets: targets)
        let result = StoreResult(apps: captured.count,
                                 windows: captured.values.reduce(0) { $0 + $1.windows.count })
        commit(displays: displays, captured: captured, backup: true)
        Log.write("Saved \(result.windows) windows in \(result.apps) apps for \(describe(displays))")
        return result
    }

    func restore(displays: [DisplayInfo], targets: [Target], dryRun: Bool = false) -> RestoreResult {
        var result = RestoreResult()
        guard let layout = layout(for: displays) else {
            result.hadLayout = false
            Log.write("No layout saved for \(describe(displays)); nothing to restore")
            return result
        }
        for target in targets {
            guard let saved = layout.apps[target.bundleID] else { continue }
            let live = liveWindows(pid: target.pid)
            for (savedIndex, liveIndex) in matchWindows(saved: saved.windows, live: live.map(\.info)) {
                let wanted = saved.windows[savedIndex].frame
                let window = live[liveIndex]
                if nearlyEqual(window.info.frame, wanted) {
                    result.inPlace += 1
                    continue
                }
                if dryRun {
                    Log.write("Would move \(target.name) “\(window.info.title.prefix(40))” \(window.info.frame) → \(wanted)")
                    result.moved += 1
                    continue
                }
                // Position, size, position: a window moved onto another display
                // can have its size clamped by the display it started on.
                let positioned = axSetPosition(window.element, wanted.origin)
                axSetSize(window.element, wanted.size)
                axSetPosition(window.element, wanted.origin)
                if positioned { result.moved += 1 } else { result.failed += 1 }
            }
        }
        Log.write("\(dryRun ? "Dry run" : "Restore") for \(describe(displays)): "
            + "\(result.moved) moved, \(result.inPlace) already in place, \(result.failed) failed")
        return result
    }
}

// MARK: - Menu-bar app

final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private var statusItem: NSStatusItem!
    private let menu = NSMenu()
    private let defaults = UserDefaults.standard

    private var settledKey = ""
    private var displaysChanged = false
    private var settle: DispatchWorkItem?
    private var lastMessage = ""

    // Auto-save writes whatever is on screen, so it must never run while the
    // windows are in a state macOS put them in: during a display change,
    // around sleep, or before a launching app's windows have been restored.
    private var autoSaveTimer: Timer?
    private var holdUntil = Date.distantPast
    private var launchHolds: [String: Date] = [:]
    private var generation = 0

    func applicationDidFinishLaunching(_ notification: Notification) {
        defaults.register(defaults: ["AutoSave": true, "RestoreOnDisplayChange": true, "RestoreOnAppLaunch": true])
        settledKey = configKey(currentDisplays())

        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        setIcon("macwindow.on.rectangle")
        menu.delegate = self
        statusItem.menu = menu

        NotificationCenter.default.addObserver(
            self, selector: #selector(screensChanged),
            name: NSApplication.didChangeScreenParametersNotification, object: nil)
        let workspace = NSWorkspace.shared.notificationCenter
        workspace.addObserver(self, selector: #selector(appLaunched(_:)),
                              name: NSWorkspace.didLaunchApplicationNotification, object: nil)
        workspace.addObserver(self, selector: #selector(willSleep),
                              name: NSWorkspace.willSleepNotification, object: nil)
        workspace.addObserver(self, selector: #selector(didWake),
                              name: NSWorkspace.didWakeNotification, object: nil)

        let timer = Timer(timeInterval: 10, repeats: true) { [weak self] _ in self?.autoSave() }
        timer.tolerance = 2
        RunLoop.main.add(timer, forMode: .common)
        autoSaveTimer = timer

        // First run: have macOS show its "allow Accessibility" prompt.
        let prompt = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
        let trusted = AXIsProcessTrustedWithOptions(prompt)
        Log.write("Limpet launched. Accessibility \(trusted ? "granted" : "not granted yet"). \(describe(currentDisplays()))")
    }

    private func setIcon(_ symbol: String) {
        let image = NSImage(systemSymbolName: symbol, accessibilityDescription: "Limpet")
        image?.isTemplate = true
        statusItem.button?.image = image
    }

    private func flash(_ message: String) {
        lastMessage = message
        setIcon("checkmark.circle")
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in
            self?.setIcon("macwindow.on.rectangle")
        }
    }

    // MARK: Menu

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        let displays = currentDisplays()

        func info(_ title: String) {
            let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
            item.isEnabled = false
            menu.addItem(item)
        }
        func action(_ title: String, _ selector: Selector, checked: Bool? = nil) {
            let item = NSMenuItem(title: title, action: selector, keyEquivalent: "")
            item.target = self
            if let checked { item.state = checked ? .on : .off }
            menu.addItem(item)
        }

        info(describe(displays))
        if let layout = Engine.shared.layout(for: displays) {
            let when = RelativeDateTimeFormatter().localizedString(for: layout.savedAt, relativeTo: Date())
            info("\(layout.windowCount) windows saved \(when)")
        } else {
            info("Nothing saved for these displays yet")
        }
        if !lastMessage.isEmpty { info(lastMessage) }
        menu.addItem(.separator())

        action("Save Window Positions", #selector(saveAll))
        action("Restore Window Positions", #selector(restoreAll))
        menu.addItem(.separator())

        action("Save Automatically", #selector(toggleAutoSave), checked: defaults.bool(forKey: "AutoSave"))
        action("Restore When Displays Change", #selector(toggleDisplayChange),
               checked: defaults.bool(forKey: "RestoreOnDisplayChange"))
        action("Restore When Apps Launch", #selector(toggleAppLaunch),
               checked: defaults.bool(forKey: "RestoreOnAppLaunch"))
        action("Open at Login", #selector(toggleLogin), checked: SMAppService.mainApp.status == .enabled)
        menu.addItem(.separator())

        if !AXIsProcessTrusted() {
            action("Allow Accessibility Access…", #selector(openAccessibilitySettings))
            menu.addItem(.separator())
        }
        action("Quit Limpet", #selector(quit))
    }

    // MARK: Actions

    /// A failed action is a popup, never a silent no-op.
    private func alert(_ title: String, _ text: String, settingsButton: Bool = false) {
        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = text
        alert.addButton(withTitle: settingsButton ? "Open System Settings" : "OK")
        if settingsButton { alert.addButton(withTitle: "Cancel") }
        if alert.runModal() == .alertFirstButtonReturn, settingsButton { openAccessibilitySettings() }
    }

    private func requireAccessibility() -> Bool {
        if AXIsProcessTrusted() { return true }
        alert("Limpet needs Accessibility access",
              "macOS only lets an app read and move other apps' windows once you allow it under "
                  + "Privacy & Security → Accessibility.",
              settingsButton: true)
        return false
    }

    @objc private func openAccessibilitySettings() {
        let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility")!
        NSWorkspace.shared.open(url)
    }

    @objc private func saveAll() {
        guard requireAccessibility() else { return }
        let displays = currentDisplays(), targets = runningTargets()
        Engine.shared.queue.async {
            let result = Engine.shared.store(displays: displays, targets: targets)
            DispatchQueue.main.async {
                if result.windows == 0 {
                    self.alert("No windows were saved", "Limpet could not read any open windows.")
                } else {
                    self.flash("Saved \(result.windows) windows in \(result.apps) apps")
                }
            }
        }
    }

    @objc private func restoreAll() {
        guard requireAccessibility() else { return }
        restore(reason: "menu", targets: runningTargets(), reportMissing: true)
    }

    private func restore(reason: String, targets: [Target], reportMissing: Bool = false) {
        let displays = currentDisplays()
        hold(60)
        Engine.shared.queue.async {
            Log.write("Restore requested (\(reason))")
            let result = Engine.shared.restore(displays: displays, targets: targets)
            DispatchQueue.main.async {
                // Unless the Mac started going to sleep meanwhile, let auto-save
                // resume once the moved windows have had a moment to settle.
                if self.holdUntil != .distantFuture { self.holdUntil = Date().addingTimeInterval(5) }
                if !result.hadLayout {
                    if reportMissing {
                        self.alert("Nothing saved for these displays",
                                   "Arrange your windows, then choose Save Window Positions.")
                    }
                } else if result.failed > 0, reportMissing {
                    self.alert("Some windows could not be moved",
                               "\(result.failed) window\(result.failed == 1 ? "" : "s") refused to move.")
                } else if result.moved > 0 {
                    self.flash("Moved \(result.moved) window\(result.moved == 1 ? "" : "s") back")
                } else if reportMissing {
                    self.flash("Everything is already in place")
                }
            }
        }
    }

    @objc private func toggleAutoSave() {
        defaults.set(!defaults.bool(forKey: "AutoSave"), forKey: "AutoSave")
    }

    @objc private func toggleDisplayChange() {
        defaults.set(!defaults.bool(forKey: "RestoreOnDisplayChange"), forKey: "RestoreOnDisplayChange")
    }

    @objc private func toggleAppLaunch() {
        defaults.set(!defaults.bool(forKey: "RestoreOnAppLaunch"), forKey: "RestoreOnAppLaunch")
    }

    @objc private func toggleLogin() {
        do {
            if SMAppService.mainApp.status == .enabled {
                try SMAppService.mainApp.unregister()
            } else {
                try SMAppService.mainApp.register()
            }
        } catch {
            alert("Could not change Open at Login", error.localizedDescription)
        }
    }

    @objc private func quit() { NSApp.terminate(nil) }

    // MARK: Auto-save

    private func hold(_ seconds: TimeInterval) {
        generation += 1
        holdUntil = max(holdUntil, Date().addingTimeInterval(seconds))
    }

    /// Every ten seconds, record where the windows are for the current display
    /// set. The last save before a display change is the layout that gets
    /// restored afterwards, so nothing here may run mid-change.
    private func autoSave() {
        guard defaults.bool(forKey: "AutoSave"), AXIsProcessTrusted(), Date() >= holdUntil else { return }
        let displays = currentDisplays()
        guard configKey(displays) == settledKey else { return }
        let now = Date()
        launchHolds = launchHolds.filter { $0.value > now }
        let targets = runningTargets().filter { launchHolds[$0.bundleID] == nil }
        let started = generation
        Engine.shared.queue.async {
            let captured = Engine.shared.capture(targets: targets)
            DispatchQueue.main.async {
                // Throw the capture away if anything happened while it was being
                // read: the windows in it may already have been moved by macOS.
                guard self.generation == started, Date() >= self.holdUntil,
                      configKey(currentDisplays()) == self.settledKey
                else { return }
                let held = self.launchHolds
                let safe = captured.filter { held[$0.key] == nil }
                Engine.shared.queue.async {
                    Engine.shared.commit(displays: displays, captured: safe, backup: false)
                }
            }
        }
    }

    // MARK: Triggers

    /// Fires for dock and menu-bar changes too, and several times while
    /// displays reconnect. Only act once the display set has really changed,
    /// and only after it has been quiet for two seconds.
    @objc private func screensChanged() {
        if configKey(currentDisplays()) != settledKey { displaysChanged = true }
        hold(displaysChanged ? 15 : 4)
        settle?.cancel()
        let work = DispatchWorkItem { [weak self] in self?.displaysSettled() }
        settle = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 2, execute: work)
    }

    private func displaysSettled() {
        let key = configKey(currentDisplays())
        let changed = displaysChanged || key != settledKey
        displaysChanged = false
        settledKey = key
        guard changed else { return }
        // Give apps a moment to finish reacting before anything is saved, even
        // when there is no layout to restore for this display set.
        hold(8)
        guard defaults.bool(forKey: "RestoreOnDisplayChange"), AXIsProcessTrusted() else { return }
        restore(reason: "displays changed", targets: runningTargets())
    }

    @objc private func appLaunched(_ notification: Notification) {
        guard let app = notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication,
              let bundleID = app.bundleIdentifier
        else { return }
        // Keep auto-save away from this app until its windows have been
        // restored; otherwise its launch positions would replace the saved ones.
        launchHolds[bundleID] = Date().addingTimeInterval(10)
        generation += 1
        guard defaults.bool(forKey: "RestoreOnAppLaunch"), AXIsProcessTrusted() else { return }
        // Give the app time to open its windows.
        DispatchQueue.main.asyncAfter(deadline: .now() + 3) { [weak self] in
            let targets = runningTargets(only: bundleID)
            guard !targets.isEmpty else { return }
            self?.restore(reason: "\(bundleID) launched", targets: targets)
        }
    }

    @objc private func willSleep() {
        // Nothing is saved from here until the wake-up restore has run.
        generation += 1
        holdUntil = .distantFuture
    }

    /// Displays often reconnect one at a time on wake and macOS shuffles
    /// windows as they do. The saved layout is the state just before sleep, so
    /// restoring it is always right, and a no-op when nothing moved.
    @objc private func didWake() {
        generation += 1
        holdUntil = Date().addingTimeInterval(20)
        DispatchQueue.main.asyncAfter(deadline: .now() + 5) { [weak self] in
            guard let self else { return }
            self.settledKey = configKey(currentDisplays())
            self.displaysChanged = false
            guard self.defaults.bool(forKey: "RestoreOnDisplayChange"), AXIsProcessTrusted() else { return }
            self.restore(reason: "woke from sleep", targets: runningTargets())
        }
    }
}

// MARK: - Entry point

/// `Limpet --status | --store | --restore [--dry-run] [--only <bundle id>]` runs once and exits,
/// for checking things from a terminal. No arguments starts the menu-bar app.
func runCommandLine(_ arguments: [String]) -> Never {
    Log.echo = true
    let displays = currentDisplays()
    let trusted = AXIsProcessTrusted()
    print("Accessibility: \(trusted ? "granted" : "NOT granted")")
    print("Displays: \(describe(displays))")
    if let layout = Engine.shared.layout(for: displays) {
        print("Saved layout: \(layout.windowCount) windows in \(layout.apps.count) apps, saved \(layout.savedAt)")
    } else {
        print("Saved layout: none for these displays")
    }
    if arguments.contains("--store") || arguments.contains("--restore") {
        guard trusted else {
            print("Cannot read or move windows without Accessibility access.")
            exit(1)
        }
        var only: String?
        if let flag = arguments.firstIndex(of: "--only"), flag + 1 < arguments.count {
            only = arguments[flag + 1]
        }
        let targets = runningTargets(only: only)
        if targets.isEmpty { print("No matching running apps.") }
        if arguments.contains("--store") {
            _ = Engine.shared.store(displays: displays, targets: targets)
        }
        if arguments.contains("--restore") {
            _ = Engine.shared.restore(displays: displays, targets: targets,
                                      dryRun: arguments.contains("--dry-run"))
        }
    }
    exit(0)
}

let arguments = Array(CommandLine.arguments.dropFirst())
if arguments.contains(where: { ["--status", "--store", "--restore"].contains($0) }) {
    runCommandLine(arguments)
}

if let bundleID = Bundle.main.bundleIdentifier,
   NSRunningApplication.runningApplications(withBundleIdentifier: bundleID).count > 1 {
    exit(0) // already running
}

let application = NSApplication.shared
let delegate = AppDelegate()
application.delegate = delegate
application.setActivationPolicy(.accessory)
application.run()
