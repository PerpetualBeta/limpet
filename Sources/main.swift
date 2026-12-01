// Limpet: remembers where your windows sit for each set of displays and puts
// them back when the displays change, an app launches, or the Mac wakes.
//
// Everything goes through the public Accessibility API (AXUIElement), plus the
// public window list (CGWindowListCopyWindowInfo) to count windows on other Spaces.

import ApplicationServices
import Cocoa
import ServiceManagement

// MARK: - Tuning

/// Every timing and threshold Limpet uses, in one place.
enum Tuning {
    /// How often auto-save records window positions.
    static let autoSaveInterval: TimeInterval = 10
    static let autoSaveTolerance: TimeInterval = 2
    /// Longest wait for one Accessibility reply before an app counts as not responding.
    static let accessibilityTimeout: Float = 2
    /// Windows smaller than this in either direction are ignored.
    static let minimumWindowSide: CGFloat = 50
    /// Child roles recorded per window for matching.
    static let childRoleLimit = 40
    /// Frames within this many points of each other count as the same.
    static let frameTolerance: CGFloat = 1

    /// Quiet time after the last screen notification before a display change is acted on.
    static let displaySettleDelay: TimeInterval = 2
    /// Auto-save pause while displays are changing.
    static let holdDuringDisplayChange: TimeInterval = 15
    /// Auto-save pause for other screen notifications (Dock, menu bar).
    static let holdDuringScreenTweak: TimeInterval = 4
    /// Auto-save pause after a display change settles, so apps can finish reacting.
    static let holdAfterDisplayChange: TimeInterval = 8
    /// Auto-save pause after a restore finishes, so moved windows can settle.
    static let holdAfterRestore: TimeInterval = 5
    /// Delay before the checking pass that follows a display-change or wake restore.
    static let secondPassDelay: TimeInterval = 3
    static let wakeRestoreDelay: TimeInterval = 5
    static let holdAfterWake: TimeInterval = 20
    /// Wait after a Space switch before reading the windows it shows.
    static let spaceSettleDelay: TimeInterval = 1

    /// How long a launching app is watched for windows it opens, and kept out of auto-save.
    static let launchWatch: TimeInterval = 30
    /// Delay before restoring windows a launching app has already opened.
    static let launchFirstRestoreDelay: TimeInterval = 1
    /// Wait after a window opens, so it has its title before it is matched.
    static let windowCreatedDelay: TimeInterval = 0.5
    /// Wait before trying again to watch an app that did not answer yet.
    static let observerRetryDelay: TimeInterval = 1

    /// Title-only changes are written at most this often.
    static let titleRefreshInterval: TimeInterval = 300
    private static let day: TimeInterval = 86_400
    /// Saved windows that are neither on screen nor accounted for are dropped after this long.
    static let forgetWindowAfter = 30 * day
    /// Apps not seen for this long are dropped from a layout.
    static let forgetAppAfter = 90 * day
    /// Layouts for display setups not used for this long are dropped.
    static let forgetLayoutAfter = 180 * day
    /// The log rolls over to Limpet.previous.log beyond this size.
    static let logLimitBytes: UInt64 = 1_000_000
    static let flashDuration: TimeInterval = 1.5
}

/// Points awarded by matchScore.
enum Score {
    static let subrole = 20
    static let title = 100
    static let document = 60
    static let childRoles = 20
    static let size = 5
    static let frame = 5
    /// A pair needs at least a matching subrole, so a dialog never takes a main window's frame.
    static let minimumPair = subrole
    /// Putting back a window not seen since the displays changed needs a title
    /// or document match, so a freshly opened window never takes an old one's place.
    static let minimumToPutBack = subrole + document
}

// MARK: - Logging

enum Log {
    static let url = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Logs/Limpet.log")
    private static let previousURL = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Logs/Limpet.previous.log")
    private static let lock = NSLock()
    private static let stamp = ISO8601DateFormatter()
    static var echo = false

    static func write(_ message: String) {
        lock.lock()
        defer { lock.unlock() }
        if echo { print(message) }
        rollOverIfNeeded()
        let line = Data("\(stamp.string(from: Date())) \(message)\n".utf8)
        if let handle = try? FileHandle(forWritingTo: url) {
            handle.seekToEndOfFile()
            handle.write(line)
            try? handle.close()
        } else {
            try? line.write(to: url)
        }
    }

    /// Keeps the log to two files of at most Tuning.logLimitBytes each.
    private static func rollOverIfNeeded() {
        let attributes = try? FileManager.default.attributesOfItem(atPath: url.path)
        let size = (attributes?[.size] as? NSNumber)?.uint64Value ?? 0
        guard size > Tuning.logLimitBytes else { return }
        try? FileManager.default.removeItem(at: previousURL)
        try? FileManager.default.moveItem(at: url, to: previousURL)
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

/// Ordinary windows each process owns on every Space, minimised ones included.
/// Reads only owners and bounds, which needs no extra permission.
func windowCountsByProcess() -> [pid_t: Int] {
    let options: CGWindowListOption = [.optionAll, .excludeDesktopElements]
    guard let list = CGWindowListCopyWindowInfo(options, kCGNullWindowID) as? [[String: Any]] else { return [:] }
    var counts: [pid_t: Int] = [:]
    for info in list {
        guard (info[kCGWindowLayer as String] as? NSNumber)?.intValue == 0,
              let pid = (info[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value,
              let boundsInfo = info[kCGWindowBounds as String] as? NSDictionary,
              let bounds = CGRect(dictionaryRepresentation: boundsInfo as CFDictionary),
              bounds.width >= Tuning.minimumWindowSide, bounds.height >= Tuning.minimumWindowSide
        else { continue }
        counts[pid, default: 0] += 1
    }
    return counts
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

/// Position, size, position: a window moved onto another display can have its
/// size clamped by the display it started on. Returns false when the window
/// refused to move.
@discardableResult
func setFrame(_ element: AXUIElement, _ frame: CGRect) -> Bool {
    let positioned = axSetPosition(element, frame.origin)
    axSetSize(element, frame.size)
    axSetPosition(element, frame.origin)
    return positioned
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
    /// When auto-save last recorded this window on screen. Files written before
    /// this field existed lack it; those windows count as seen at the layout's savedAt.
    var lastSeen: Date?

    /// The same window without its timestamp, for comparing what was recorded.
    var withoutTimestamp: SavedWindow {
        var copy = self
        copy.lastSeen = nil
        return copy
    }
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

/// A window to put back, and where.
typealias Move = (element: AXUIElement, frame: CGRect)

/// What one app shows through the Accessibility API.
struct WindowScan {
    /// Ordinary windows on the current Space: the ones that can be saved and moved.
    var visible: [LiveWindow] = []
    /// Minimised and full-screen windows: present, but with no frame worth saving.
    var hidden: [SavedWindow] = []
    /// False when the app did not answer in time. It is then left alone.
    var responsive = true
}

/// One app's windows as auto-save or a manual save read them.
struct AppCapture {
    var name: String
    var scan: WindowScan
    /// Ordinary windows the app owns on every Space, from the window server.
    var total: Int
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

/// The app's ordinary windows. Minimised and full-screen windows are listed
/// apart: their frames are neither saved nor restored, but they still claim
/// their saved entries so those are kept.
func scanWindows(pid: pid_t) -> WindowScan {
    let app = AXUIElementCreateApplication(pid)
    AXUIElementSetMessagingTimeout(app, Tuning.accessibilityTimeout)
    var raw: CFTypeRef?
    // A hung app would make every later call wait out the timeout too.
    if AXUIElementCopyAttributeValue(app, kAXWindowsAttribute as CFString, &raw) == .cannotComplete {
        return WindowScan(responsive: false)
    }
    var scan = WindowScan()
    for window in (raw as? [AXUIElement]) ?? [] {
        let subrole = axString(window, kAXSubroleAttribute) ?? ""
        guard subrole == "AXStandardWindow" || subrole == "AXDialog" else { continue }
        let hidden = axBool(window, kAXMinimizedAttribute) == true || axBool(window, "AXFullScreen") == true
        let origin = axPoint(window, kAXPositionAttribute)
        let size = axSize(window, kAXSizeAttribute)
        let roles = axElements(window, kAXChildrenAttribute).prefix(Tuning.childRoleLimit)
            .map { axString($0, kAXRoleAttribute) ?? "?" }
        let info = SavedWindow(
            title: axString(window, kAXTitleAttribute) ?? "",
            subrole: subrole,
            childRoles: Array(roles),
            document: axString(window, kAXDocumentAttribute),
            frame: CGRect(origin: origin ?? .zero, size: size ?? .zero))
        if hidden {
            scan.hidden.append(info)
            continue
        }
        guard origin != nil, let size,
              size.width >= Tuning.minimumWindowSide, size.height >= Tuning.minimumWindowSide
        else { continue }
        scan.visible.append(LiveWindow(element: window, info: info))
    }
    return scan
}

// MARK: - Matching

func matchScore(_ saved: SavedWindow, _ live: SavedWindow) -> Int {
    var score = 0
    if saved.subrole == live.subrole { score += Score.subrole }
    if !saved.title.isEmpty, saved.title == live.title { score += Score.title }
    if let document = saved.document, !document.isEmpty, document == live.document { score += Score.document }
    if saved.childRoles == live.childRoles { score += Score.childRoles }
    if saved.frame.size == live.frame.size { score += Score.size }
    if saved.frame == live.frame { score += Score.frame }
    return score
}

/// How far apart two frames are, for breaking ties between equal scores.
func frameDistance(_ a: CGRect, _ b: CGRect) -> CGFloat {
    abs(a.minX - b.minX) + abs(a.minY - b.minY) + abs(a.width - b.width) + abs(a.height - b.height)
}

/// Best pairs first; each saved and each live window is used once. Equal
/// scores (several "zsh" windows, untitled windows) go to the closest frames,
/// so look-alike windows keep their own places instead of following z-order.
/// Returns (saved index, live index).
func matchWindows(saved: [SavedWindow], live: [SavedWindow]) -> [(Int, Int)] {
    var candidates: [(score: Int, distance: CGFloat, saved: Int, live: Int)] = []
    for (s, savedWindow) in saved.enumerated() {
        for (l, liveWindow) in live.enumerated() {
            let score = matchScore(savedWindow, liveWindow)
            if score >= Score.minimumPair {
                candidates.append((score, frameDistance(savedWindow.frame, liveWindow.frame), s, l))
            }
        }
    }
    candidates.sort { a, b in
        if a.score != b.score { return a.score > b.score }
        if a.distance != b.distance { return a.distance < b.distance }
        return (a.saved, a.live) < (b.saved, b.live)
    }
    var usedSaved = Set<Int>(), usedLive = Set<Int>(), pairs: [(Int, Int)] = []
    for candidate in candidates where !usedSaved.contains(candidate.saved) && !usedLive.contains(candidate.live) {
        usedSaved.insert(candidate.saved)
        usedLive.insert(candidate.live)
        pairs.append((candidate.saved, candidate.live))
    }
    return pairs
}

func nearlyEqual(_ a: CGRect, _ b: CGRect) -> Bool {
    abs(a.minX - b.minX) <= Tuning.frameTolerance && abs(a.minY - b.minY) <= Tuning.frameTolerance
        && abs(a.width - b.width) <= Tuning.frameTolerance && abs(a.height - b.height) <= Tuning.frameTolerance
}

// MARK: - Merging

struct MergedApp {
    var app: SavedApp
    /// Windows to put back because they had not been seen since the displays changed.
    var moves: [Move]
    /// True when a frame changed, a window opened or closed, or a window was seen
    /// for the first time since the displays changed. Title-only changes are not.
    var significant: Bool
}

/// Folds one app's captured windows into what was saved for it, window by
/// window. Windows the capture cannot see (on another Space, minimised or full
/// screen) keep their saved frames, as long as the window server says the app
/// still has that many windows somewhere.
func merge(saved: SavedApp?, capture: AppCapture, layoutSavedAt: Date, staleBefore: Date?, now: Date) -> MergedApp {
    let old = saved?.windows ?? []
    let live = capture.scan.visible
    var windows: [SavedWindow] = []
    var moves: [Move] = []
    var significant = false
    var usedOld = Set<Int>(), usedLive = Set<Int>()

    func lastSeen(_ window: SavedWindow) -> Date { window.lastSeen ?? layoutSavedAt }

    for (s, l) in matchWindows(saved: old, live: live.map(\.info)) {
        usedOld.insert(s)
        usedLive.insert(l)
        let previous = old[s]
        var window = live[l].info
        if let staleBefore, lastSeen(previous) < staleBefore {
            // First sighting since the displays changed, for example after a
            // Space switch: record it, and put it back if it is out of place.
            significant = true
            if matchScore(previous, window) >= Score.minimumToPutBack, !nearlyEqual(window.frame, previous.frame) {
                moves.append((element: live[l].element, frame: previous.frame))
                window.frame = previous.frame
            }
        }
        if !nearlyEqual(window.frame, previous.frame) { significant = true }
        window.lastSeen = now
        windows.append(window)
    }
    for (l, liveWindow) in live.enumerated() where !usedLive.contains(l) {
        var window = liveWindow.info
        window.lastSeen = now
        windows.append(window)
        significant = true
    }

    // Saved windows that are minimised or full screen keep their frames.
    let unmatched = old.indices.filter { !usedOld.contains($0) }
    for (u, _) in matchWindows(saved: unmatched.map { old[$0] }, live: capture.scan.hidden) {
        usedOld.insert(unmatched[u])
        windows.append(old[unmatched[u]])
    }

    // The rest are on another Space or closed. Keep as many as the app has
    // windows beyond those accounted for, most recently seen first.
    let room = max(0, capture.total - live.count - capture.scan.hidden.count)
    let rest = old.indices.filter { !usedOld.contains($0) }.map { old[$0] }
    let kept = rest
        .filter { now.timeIntervalSince(lastSeen($0)) < Tuning.forgetWindowAfter }
        .sorted { lastSeen($0) > lastSeen($1) }
        .prefix(room)
    windows += kept
    if kept.count < rest.count { significant = true }

    return MergedApp(app: SavedApp(name: capture.name, windows: windows), moves: moves, significant: significant)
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
    /// round trip per app), so call it on `queue`. Apps that do not respond,
    /// or show no windows, are left out and keep what was saved for them.
    func capture(targets: [Target]) -> [String: AppCapture] {
        let totals = windowCountsByProcess()
        var captured: [String: AppCapture] = [:]
        for target in targets {
            let scan = scanWindows(pid: target.pid)
            guard scan.responsive, !(scan.visible.isEmpty && scan.hidden.isEmpty) else { continue }
            let total = totals[target.pid] ?? 0
            if var existing = captured[target.bundleID] {
                existing.scan.visible += scan.visible
                existing.scan.hidden += scan.hidden
                existing.total += total
                captured[target.bundleID] = existing
            } else {
                captured[target.bundleID] = AppCapture(name: target.name, scan: scan, total: total)
            }
        }
        return captured
    }

    /// Merges captured windows into the layout for this display set and returns
    /// the windows to put back. Apps that were not captured keep what was saved
    /// for them before. With `throttleTitles`, a change to titles alone is
    /// written at most every Tuning.titleRefreshInterval, so a busy title does
    /// not rewrite the file on every pass. Also drops windows, apps and layouts
    /// unused for longer than the Tuning limits.
    @discardableResult
    func commit(displays: [DisplayInfo], captured: [String: AppCapture], backup: Bool,
                staleBefore: Date? = nil, throttleTitles: Bool = true) -> [Move] {
        lock.lock()
        defer { lock.unlock() }
        let now = Date()
        let key = configKey(displays)
        var layouts = load()
        let existing = layouts[key]
        let previousSave = existing?.savedAt ?? .distantPast
        var layout = existing ?? Layout(displays: displays, apps: [:], savedAt: previousSave)
        var significant = existing == nil
        var differs = false
        var moves: [Move] = []

        for (bundleID, capture) in captured {
            let saved = layout.apps[bundleID]
            let merged = merge(saved: saved, capture: capture, layoutSavedAt: previousSave,
                               staleBefore: staleBefore, now: now)
            significant = significant || merged.significant
            differs = differs || merged.app.name != saved?.name
                || merged.app.windows.map(\.withoutTimestamp) != (saved?.windows ?? []).map(\.withoutTimestamp)
            moves += merged.moves
            layout.apps[bundleID] = merged.app
        }

        let titlesDue = !throttleTitles || now.timeIntervalSince(previousSave) >= Tuning.titleRefreshInterval
        guard significant || (differs && titlesDue) else { return [] }

        layout.displays = displays
        layout.savedAt = now
        layout.apps = layout.apps.filter { bundleID, app in
            if captured[bundleID] != nil { return true }
            let newest = app.windows.map { $0.lastSeen ?? previousSave }.max() ?? previousSave
            return now.timeIntervalSince(newest) < Tuning.forgetAppAfter
        }
        layouts[key] = layout
        layouts = layouts.filter { $0.key == key || now.timeIntervalSince($0.value.savedAt) < Tuning.forgetLayoutAfter }
        persist(layouts, backup: backup)
        return moves
    }

    /// Puts back windows that auto-save found out of place on their first
    /// sighting since the displays changed.
    func place(_ moves: [Move]) {
        guard !moves.isEmpty else { return }
        let failed = moves.filter { !setFrame($0.element, $0.frame) }.count
        Log.write("Put back \(moves.count - failed) windows not seen since the displays changed, \(failed) failed")
    }

    /// A manual save: capture and commit in one step.
    func store(displays: [DisplayInfo], targets: [Target]) -> StoreResult {
        let captured = capture(targets: targets)
        let result = StoreResult(apps: captured.count,
                                 windows: captured.values.reduce(0) { $0 + $1.scan.visible.count })
        commit(displays: displays, captured: captured, backup: true, throttleTitles: false)
        Log.write("Saved \(result.windows) windows in \(result.apps) apps for \(describe(displays))")
        return result
    }

    /// Moves the targets' windows to their saved frames. With `only`, every
    /// window is still matched, but only that one is moved.
    func restore(displays: [DisplayInfo], targets: [Target], dryRun: Bool = false,
                 only: AXUIElement? = nil) -> RestoreResult {
        var result = RestoreResult()
        guard let layout = layout(for: displays) else {
            result.hadLayout = false
            Log.write("No layout saved for \(describe(displays)); nothing to restore")
            return result
        }
        var unresponsive: [String] = []
        for target in targets {
            guard let saved = layout.apps[target.bundleID] else { continue }
            let scan = scanWindows(pid: target.pid)
            guard scan.responsive else {
                unresponsive.append(target.name)
                continue
            }
            let live = scan.visible
            for (savedIndex, liveIndex) in matchWindows(saved: saved.windows, live: live.map(\.info)) {
                let wanted = saved.windows[savedIndex].frame
                let window = live[liveIndex]
                if let only, !CFEqual(window.element, only) { continue }
                if nearlyEqual(window.info.frame, wanted) {
                    result.inPlace += 1
                    continue
                }
                if dryRun {
                    Log.write("Would move \(target.name) “\(window.info.title.prefix(40))” \(window.info.frame) → \(wanted)")
                    result.moved += 1
                    continue
                }
                if setFrame(window.element, wanted) { result.moved += 1 } else { result.failed += 1 }
            }
        }
        if !unresponsive.isEmpty {
            Log.write("Skipped apps not responding: \(unresponsive.joined(separator: ", "))")
        }
        Log.write("\(dryRun ? "Dry run" : "Restore") for \(describe(displays)): "
            + "\(result.moved) moved, \(result.inPlace) already in place, \(result.failed) failed")
        return result
    }
}

// MARK: - Launch watching

/// Reports each window a launching app opens, for a while after launch,
/// because many apps open their windows well after launch has finished.
final class LaunchWatcher {
    var onWindowCreated: ((pid_t, AXUIElement) -> Void)?
    private var observers: [pid_t: AXObserver] = [:]

    func watch(pid: pid_t, for duration: TimeInterval, retry: Bool = true) {
        var created: AXObserver?
        guard AXObserverCreate(pid, windowCreatedCallback, &created) == .success, let observer = created else { return }
        let refcon = Unmanaged.passUnretained(self).toOpaque()
        let app = AXUIElementCreateApplication(pid)
        guard AXObserverAddNotification(observer, app, kAXWindowCreatedNotification as CFString, refcon) == .success
        else {
            // The app may not answer Accessibility requests yet.
            if retry {
                DispatchQueue.main.asyncAfter(deadline: .now() + Tuning.observerRetryDelay) { [weak self] in
                    self?.watch(pid: pid, for: duration - Tuning.observerRetryDelay, retry: false)
                }
            }
            return
        }
        stop(pid: pid)
        CFRunLoopAddSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(observer), .commonModes)
        observers[pid] = observer
        DispatchQueue.main.asyncAfter(deadline: .now() + duration) { [weak self] in self?.stop(pid: pid) }
    }

    func stop(pid: pid_t) {
        guard let observer = observers.removeValue(forKey: pid) else { return }
        CFRunLoopRemoveSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(observer), .commonModes)
    }
}

private func windowCreatedCallback(_ observer: AXObserver, _ element: AXUIElement,
                                   _ notification: CFString, _ refcon: UnsafeMutableRawPointer?) {
    guard let refcon else { return }
    var pid: pid_t = 0
    guard AXUIElementGetPid(element, &pid) == .success else { return }
    Unmanaged<LaunchWatcher>.fromOpaque(refcon).takeUnretainedValue().onWindowCreated?(pid, element)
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
    // around sleep, while a restore runs, or before a launching app's windows
    // have been restored.
    private var autoSaveTimer: Timer?
    private var holdUntil = Date.distantPast
    private var restoresRunning = 0
    private var launchHolds: [String: Date] = [:]
    private var generation = 0

    /// When the displays last changed or the Mac last woke, if Limpet restored
    /// then. Saved windows not seen since are put back the first time they
    /// appear: after a Space switch, un-minimising or leaving full screen.
    private var lastDisplayChange: Date?
    private let launchWatcher = LaunchWatcher()

    private var canSave: Bool { restoresRunning == 0 && Date() >= holdUntil }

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
        workspace.addObserver(self, selector: #selector(spaceChanged),
                              name: NSWorkspace.activeSpaceDidChangeNotification, object: nil)
        launchWatcher.onWindowCreated = { [weak self] pid, window in self?.windowCreated(pid: pid, window: window) }

        let timer = Timer(timeInterval: Tuning.autoSaveInterval, repeats: true) { [weak self] _ in self?.autoSave() }
        timer.tolerance = Tuning.autoSaveTolerance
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
        DispatchQueue.main.asyncAfter(deadline: .now() + Tuning.flashDuration) { [weak self] in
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

    private func restore(reason: String, targets: [Target], window: AXUIElement? = nil, reportMissing: Bool = false) {
        let displays = currentDisplays()
        restoresRunning += 1
        generation += 1
        Engine.shared.queue.async {
            Log.write("Restore requested (\(reason))")
            let result = Engine.shared.restore(displays: displays, targets: targets, only: window)
            DispatchQueue.main.async {
                self.restoresRunning -= 1
                // Let auto-save resume once the moved windows have had a moment
                // to settle, without cutting short a longer pause already set
                // (sleep, wake or a display change).
                self.holdUntil = max(self.holdUntil, Date().addingTimeInterval(Tuning.holdAfterRestore))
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

    /// Restores, then checks again a moment later: macOS and some apps keep
    /// moving windows for a few seconds after the displays settle.
    private func restoreWithSecondPass(reason: String) {
        let key = configKey(currentDisplays())
        hold(Tuning.secondPassDelay + Tuning.holdAfterRestore)
        restore(reason: reason, targets: runningTargets())
        DispatchQueue.main.asyncAfter(deadline: .now() + Tuning.secondPassDelay) { [weak self] in
            guard let self, self.holdUntil != .distantFuture, configKey(currentDisplays()) == key else { return }
            self.restore(reason: "\(reason), second pass", targets: runningTargets())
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

    /// Every Tuning.autoSaveInterval, record where the windows are for the
    /// current display set. The last save before a display change is the layout
    /// that gets restored afterwards, so nothing here may run mid-change. The
    /// same pass puts back windows not seen since the displays changed.
    private func autoSave() {
        guard defaults.bool(forKey: "AutoSave"), AXIsProcessTrusted(), canSave else { return }
        let displays = currentDisplays()
        guard configKey(displays) == settledKey else { return }
        let now = Date()
        launchHolds = launchHolds.filter { $0.value > now }
        let targets = runningTargets().filter { launchHolds[$0.bundleID] == nil }
        let started = generation
        let staleBefore = lastDisplayChange
        Engine.shared.queue.async {
            let captured = Engine.shared.capture(targets: targets)
            DispatchQueue.main.async {
                // Throw the capture away if anything happened while it was being
                // read: the windows in it may already have been moved by macOS.
                guard self.generation == started, self.canSave,
                      configKey(currentDisplays()) == self.settledKey
                else { return }
                let held = self.launchHolds
                let safe = captured.filter { held[$0.key] == nil }
                Engine.shared.queue.async {
                    let moves = Engine.shared.commit(displays: displays, captured: safe, backup: false,
                                                     staleBefore: staleBefore)
                    Engine.shared.place(moves)
                }
            }
        }
    }

    // MARK: Triggers

    /// Fires for dock and menu-bar changes too, and several times while
    /// displays reconnect. Only act once the display set has really changed,
    /// and only after it has been quiet for Tuning.displaySettleDelay.
    @objc private func screensChanged() {
        if configKey(currentDisplays()) != settledKey { displaysChanged = true }
        hold(displaysChanged ? Tuning.holdDuringDisplayChange : Tuning.holdDuringScreenTweak)
        settle?.cancel()
        let work = DispatchWorkItem { [weak self] in self?.displaysSettled() }
        settle = work
        DispatchQueue.main.asyncAfter(deadline: .now() + Tuning.displaySettleDelay, execute: work)
    }

    private func displaysSettled() {
        let key = configKey(currentDisplays())
        let changed = displaysChanged || key != settledKey
        displaysChanged = false
        settledKey = key
        guard changed else { return }
        // Give apps a moment to finish reacting before anything is saved, even
        // when there is no layout to restore for this display set.
        hold(Tuning.holdAfterDisplayChange)
        guard defaults.bool(forKey: "RestoreOnDisplayChange"), AXIsProcessTrusted() else { return }
        lastDisplayChange = Date()
        restoreWithSecondPass(reason: "displays changed")
    }

    /// The Space just shown may hold windows not seen since the displays
    /// changed. Run a save pass straight away, which puts those back.
    @objc private func spaceChanged() {
        generation += 1
        guard lastDisplayChange != nil else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + Tuning.spaceSettleDelay) { [weak self] in
            self?.autoSave()
        }
    }

    @objc private func appLaunched(_ notification: Notification) {
        guard let app = notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication,
              let bundleID = app.bundleIdentifier
        else { return }
        // Keep auto-save away from this app while its windows open and are
        // restored; otherwise its launch positions would replace the saved ones.
        launchHolds[bundleID] = Date().addingTimeInterval(Tuning.launchWatch)
        generation += 1
        guard defaults.bool(forKey: "RestoreOnAppLaunch"), AXIsProcessTrusted() else { return }
        let pid = app.processIdentifier
        launchWatcher.watch(pid: pid, for: Tuning.launchWatch)
        // Windows the app opened before the watcher started.
        DispatchQueue.main.asyncAfter(deadline: .now() + Tuning.launchFirstRestoreDelay) { [weak self] in
            let targets = runningTargets(only: bundleID).filter { $0.pid == pid }
            guard !targets.isEmpty else { return }
            self?.restore(reason: "\(bundleID) launched", targets: targets)
        }
    }

    /// A watched app opened a window. Put that window back, and only that one,
    /// so windows the user has already moved stay where they are.
    private func windowCreated(pid: pid_t, window: AXUIElement) {
        DispatchQueue.main.asyncAfter(deadline: .now() + Tuning.windowCreatedDelay) { [weak self] in
            guard let bundleID = NSRunningApplication(processIdentifier: pid)?.bundleIdentifier else { return }
            let targets = runningTargets(only: bundleID).filter { $0.pid == pid }
            guard !targets.isEmpty else { return }
            self?.restore(reason: "\(bundleID) opened a window", targets: targets, window: window)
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
        holdUntil = Date().addingTimeInterval(Tuning.holdAfterWake)
        DispatchQueue.main.asyncAfter(deadline: .now() + Tuning.wakeRestoreDelay) { [weak self] in
            guard let self else { return }
            self.settledKey = configKey(currentDisplays())
            self.displaysChanged = false
            guard self.defaults.bool(forKey: "RestoreOnDisplayChange"), AXIsProcessTrusted() else { return }
            self.lastDisplayChange = Date()
            self.restoreWithSecondPass(reason: "woke from sleep")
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
