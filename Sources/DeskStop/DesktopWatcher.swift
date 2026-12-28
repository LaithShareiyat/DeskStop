import AppKit
import IconLayoutCore

/// What DeskStop does when the desktop changes after it matched the layout
/// in use (Settings › General).
enum DesktopChangeMode: String, CaseIterable, Identifiable {
    case off, ask, automatic

    var id: String { rawValue }

    var title: String {
        switch self {
        case .off: return "Do nothing"
        case .ask: return "Ask first"
        case .automatic: return "Update automatically"
        }
    }
}

extension UserDefaults {
    private static let desktopChangeModeKey = "desktopChangeMode"

    /// Ask by default: the feature is found, and nothing is saved without a click.
    var desktopChangeMode: DesktopChangeMode {
        get { string(forKey: Self.desktopChangeModeKey).flatMap(DesktopChangeMode.init(rawValue:)) ?? .ask }
        set { set(newValue.rawValue, forKey: Self.desktopChangeModeKey) }
    }
}

/// The layout in use on each display setup: the one last restored or saved
/// there. Stored as one `[setup key: layout UUID]` dictionary in UserDefaults.
enum ActiveLayouts {
    private static let key = "activeLayoutBySetup"

    private static var map: [String: String] {
        get { UserDefaults.standard.dictionary(forKey: key) as? [String: String] ?? [:] }
        set { UserDefaults.standard.set(newValue, forKey: key) }
    }

    static func id(forSetup setup: String) -> UUID? {
        map[setup].flatMap(UUID.init(uuidString:))
    }

    static func set(_ id: UUID, forSetup setup: String) {
        map[setup] = id.uuidString
    }

    static func clear(setup: String) {
        map[setup] = nil
    }

    static func remove(id: UUID) {
        map = map.filter { $0.value != id.uuidString }
    }
}

extension Notification.Name {
    /// A layout was just restored or saved; its id is in `ActiveLayouts`.
    static let deskStopLayoutInUse = Notification.Name("DeskStopLayoutInUse")
    /// Something other than the user is about to move icons, or replaced the
    /// layouts (a restore, an undo, a backup import).
    static let deskStopDesktopRewritten = Notification.Name("DeskStopDesktopRewritten")
}

/// Keeps the layout in use up to date with the desktop, or asks to, as
/// Settings › General says. `LayoutSync` decides what each snapshot means;
/// this class decides when to take one and acts on the answer.
///
/// It asks Finder on a timer rather than watching `~/Desktop`: opening that
/// folder needs a macOS permission DeskStop doesn't otherwise ask for.
final class DesktopWatcher {
    static let checkInterval: TimeInterval = 30
    /// A change must look the same this much later before anything happens,
    /// so a burst of drags is one update and nothing is saved mid-drag.
    static let confirmDelay: TimeInterval = 10
    /// After a restore or save, before the desktop is snapshotted as the baseline.
    static let rebaseDelay: TimeInterval = 2
    /// After a display change or wake, while macOS and Finder re-lay out icons.
    static let quietAfterScreenChange: TimeInterval = 15
    /// After launch, often login, while Finder and iCloud Desktop load.
    static let quietAfterLaunch: TimeInterval = 60
    /// The last desktop seen while tracking, kept across a relaunch so a change
    /// left unanswered is still followed after a restart.
    private static let memoryKey = "desktopLastSeen"

    private let presetStore: PresetStore
    private let defaults: DefaultPresetStore
    private let displayMonitor: DisplayMonitor
    private let notify: (String, String) -> Void
    private let rebuildMenu: () -> Void
    private var sync = LayoutSync()
    private var timer: Timer?
    private var followUp: DispatchWorkItem?
    private var quietUntil = Date.distantPast

    init(presetStore: PresetStore,
         defaults: DefaultPresetStore,
         displayMonitor: DisplayMonitor,
         notify: @escaping (String, String) -> Void,
         rebuildMenu: @escaping () -> Void) {
        self.presetStore = presetStore
        self.defaults = defaults
        self.displayMonitor = displayMonitor
        self.notify = notify
        self.rebuildMenu = rebuildMenu
    }

    // MARK: - Reports from restore and save paths

    // Static, so the Shortcuts actions and the schedule runner can report
    // without a reference. Posted on main, in order, whatever thread they
    // were called on.

    /// `id` was just restored (icons written) or saved on `setupKey`.
    static func layoutInUse(_ id: UUID, setupKey: String) {
        ActiveLayouts.set(id, forSetup: setupKey)
        post(.deskStopLayoutInUse)
    }

    /// Icons are about to be moved by DeskStop, or the layouts were replaced.
    static func desktopRewritten() {
        post(.deskStopDesktopRewritten)
    }

    /// Undo put back an arrangement no layout describes.
    static func forgetActive(setupKey: String) {
        ActiveLayouts.clear(setup: setupKey)
        post(.deskStopDesktopRewritten)
    }

    static func layoutDeleted(_ id: UUID) {
        ActiveLayouts.remove(id: id)
        post(.deskStopDesktopRewritten)
    }

    private static func post(_ name: Notification.Name) {
        DispatchQueue.main.async { NotificationCenter.default.post(name: name, object: nil) }
    }

    // MARK: - Lifecycle

    func start() {
        let center = NotificationCenter.default
        center.addObserver(self, selector: #selector(layoutWasUsed),
                           name: .deskStopLayoutInUse, object: nil)
        center.addObserver(self, selector: #selector(desktopWasRewritten),
                           name: .deskStopDesktopRewritten, object: nil)
        center.addObserver(self, selector: #selector(screensChanged),
                           name: NSApplication.didChangeScreenParametersNotification, object: nil)
        NSWorkspace.shared.notificationCenter.addObserver(
            self, selector: #selector(screensChanged),
            name: NSWorkspace.didWakeNotification, object: nil)

        // A question left from the last run may be about a desktop that has
        // changed since; and at login Finder or iCloud may still be loading.
        Notifier.shared.withdrawUpdatePrompt()
        quietUntil = Date().addingTimeInterval(Self.quietAfterLaunch)
        loadMemory()

        // Runs whatever the mode: an Off check returns before touching Finder.
        // Default mode, so it never fires while a menu is being tracked.
        let t = Timer(timeInterval: Self.checkInterval, repeats: true) { [weak self] _ in
            // A pending follow-up runs its check on time; running one now could
            // confirm a change seconds after it was first seen, mid-drag.
            guard let self, self.followUp == nil else { return }
            self.check()
        }
        t.tolerance = 10
        RunLoop.main.add(t, forMode: .default)
        timer = t
    }

    /// Keeps tracking: nothing has moved the icons. The next check judges the
    /// desktop under the new mode, so a change already asked about is saved
    /// when switching to automatic.
    func modeChanged() {
        followUp?.cancel()
        followUp = nil
        sync.reconsider()
        Notifier.shared.withdrawUpdatePrompt()
    }

    /// The Update button on a desktop-changed notification.
    func updateFromPrompt(_ id: UUID) {
        guard let layout = presetStore.find(id: id) else { return }
        let current = displayMonitor.currentConfiguration
        guard layout.categoryKey == current.key else {
            Alerts.show(title: "Can't update \u{201C}\(layout.name)\u{201D} on these displays",
                        info: "It was saved for \(layout.displaySetupName), but you're on \(current.displayName). Connect those displays and try again.",
                        style: .warning)
            return
        }
        // The question only holds while the change it was about is still being
        // tracked: after a re-dock or relaunch the desktop may be re-laid out.
        guard let asked = sync.pendingQuestion(LayoutSync.Key(setup: current.key, layout: id.uuidString)) else {
            Notifier.shared.withdrawUpdatePrompt()
            Alerts.show(title: "\u{201C}\(layout.name)\u{201D} wasn't updated",
                        info: "Your displays or desktop have changed since DeskStop asked. If your desktop looks right, choose Update from Current Desktop for this layout.")
            return
        }
        do {
            let positions = try IconArrangement.snapshot().positions
            // Save only the desktop the user was asked about, even a mostly
            // empty one they chose to keep.
            guard !DesktopChange.differs(asked, positions.map(Self.spot)) else {
                Alerts.show(title: "\u{201C}\(layout.name)\u{201D} wasn't updated",
                            info: "Your desktop changed again after DeskStop asked. It will ask about the latest version shortly.")
                schedule(after: Self.confirmDelay)
                return
            }
            try presetStore.updatePositions(id: id, positions: positions)
            rebuildMenu()
            notify("Updated \u{201C}\(layout.name)\u{201D}",
                   "Saved your current desktop for \(layout.displaySetupName).")
        } catch {
            Alerts.show(title: "Couldn't update the layout",
                        info: "\(error.localizedDescription)\n\n\(error)",
                        style: .warning)
        }
    }

    // MARK: - Events

    /// A question about the layout's old positions no longer holds.
    @objc private func layoutWasUsed() {
        sync.forget()
        sync.reconsider()
        Notifier.shared.withdrawUpdatePrompt()
        schedule(after: Self.rebaseDelay, rebase: true)
    }

    @objc private func desktopWasRewritten() {
        followUp?.cancel()
        followUp = nil
        sync.reset()
        saveMemory()
        Notifier.shared.withdrawUpdatePrompt()
    }

    @objc private func screensChanged() {
        stopTracking()
        quietUntil = Date().addingTimeInterval(Self.quietAfterScreenChange)
    }

    /// Until the desktop matches the layout again, or is back as last seen. A
    /// question already asked goes too, since the desktop it was about may be
    /// re-laid out by now; it's asked again if the change is still there.
    private func stopTracking() {
        followUp?.cancel()
        followUp = nil
        sync.forget()
        sync.reconsider()
        Notifier.shared.withdrawUpdatePrompt()
    }

    private func schedule(after delay: TimeInterval, rebase: Bool = false) {
        followUp?.cancel()
        let work = DispatchWorkItem { [weak self] in
            self?.followUp = nil
            self?.check(rebase: rebase)
        }
        followUp = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }

    // MARK: - Checking

    private func check(rebase: Bool = false) {
        let mode = UserDefaults.standard.desktopChangeMode
        // Cheapest first. The permission is only read, never asked for: a
        // background check must not put up the Finder prompt.
        guard mode != .off,
              UserDefaults.standard.hasCompletedOnboarding,
              !DisplayArrangementApplier.isBusy,
              Date() >= quietUntil,
              Permissions.finderAutomationStatus() == .granted
        else { return }
        // Sort By or Stacks moves every icon; switching back to None leaves
        // them in sorted spots. Never treat that as the user's arrangement.
        guard FinderSettings.read().positionsAreEditable else {
            if sync.isArmed { stopTracking() }
            return
        }

        let desktop: [IconSpot]
        let started = Date()
        do {
            var snapshot = try IconArrangement.snapshot()
            // Finder can leave an icon off every display when one is unplugged,
            // where no one can see it. Brought back with or without a layout.
            if !snapshot.offscreen.isEmpty, !IconArrangement.bringBackLost().isEmpty {
                snapshot = try IconArrangement.snapshot()
            }
            desktop = snapshot.positions.map(Self.spot)
        } catch {
            NSLog("DeskStop desktop check skipped: \(error.localizedDescription)")
            return
        }
        // Runs on the main thread: worth knowing if a large desktop makes it slow.
        let took = Date().timeIntervalSince(started)
        if took > 0.25 {
            NSLog("DeskStop desktop check took \(String(format: "%.2f", took)) s for \(desktop.count) icons")
        }

        let setup = displayMonitor.currentConfiguration.key
        // Layouts for these displays that put icons back; none, nothing to keep
        // up to date.
        let usable = presetStore.list().filter {
            $0.categoryKey == setup && $0.restoreIconPositions != false && !$0.positions.isEmpty
        }
        guard !usable.isEmpty else {
            sync.forget()
            return
        }
        guard let layout = activeLayout(forSetup: setup, among: usable, desktop: desktop) else {
            sync.forget()
            return
        }
        let saved = IconArrangement.onScreen(layout.positions).map(Self.spot)
        let key = LayoutSync.Key(setup: setup, layout: layout.id.uuidString)
        // Just restored or saved: track from the layout itself, so files it
        // lacks (added since, or moved aside by the restore) still reach it.
        if rebase { sync.rebase(saved, key: key) }

        switch sync.observe(desktop, layout: saved, key: key, automatic: mode == .automatic) {
        case .idle:
            break
        case .armed:
            NSLog("DeskStop tracking desktop changes for '\(layout.name)'")
        case .waitToConfirm:
            schedule(after: Self.confirmDelay)
        case .update(let spots):
            do {
                try presetStore.updatePositions(id: layout.id, positions: spots.map(Self.position))
                NSLog("DeskStop updated '\(layout.name)' to match the desktop (\(spots.count) icons)")
                rebuildMenu()
            } catch {
                NSLog("DeskStop couldn't update '\(layout.name)': \(error)")
            }
        case .ask(let spots):
            // Say so when most icons have gone: Finder or iCloud may still be
            // loading, and Update would save the gaps.
            let body = DesktopChange.isSuspiciousLoss(baseline: saved, current: spots)
                ? "Most of its icons are no longer on your desktop. Update only if you removed them."
                : "Your desktop has changed since this layout was saved for \(layout.displaySetupName)."
            Notifier.shared.askToUpdate(layoutID: layout.id,
                                        title: "Update \u{201C}\(layout.name)\u{201D}?",
                                        body: body)
        case .withdrawAsk:
            Notifier.shared.withdrawUpdatePrompt()
        }
        saveMemory()
    }

    private func saveMemory() {
        guard let memory = sync.memory,
              let icons = try? JSONEncoder().encode(memory.desktop.map(Self.position))
        else {
            UserDefaults.standard.removeObject(forKey: Self.memoryKey)
            return
        }
        let value: [String: Any] = ["setup": memory.key.setup, "layout": memory.key.layout, "icons": icons]
        // Only when it changed: most checks see the same desktop.
        if (UserDefaults.standard.dictionary(forKey: Self.memoryKey) as NSDictionary?)?.isEqual(to: value) != true {
            UserDefaults.standard.set(value, forKey: Self.memoryKey)
        }
    }

    private func loadMemory() {
        guard let saved = UserDefaults.standard.dictionary(forKey: Self.memoryKey),
              let setup = saved["setup"] as? String,
              let layout = saved["layout"] as? String,
              let data = saved["icons"] as? Data,
              let icons = try? JSONDecoder().decode([IconPosition].self, from: data)
        else { return }
        sync.recall(icons.map(Self.spot), key: LayoutSync.Key(setup: setup, layout: layout))
    }

    /// The layout last restored or saved on `setup`, else its auto-restore
    /// layout. With neither (first run after updating, no auto-restore), the
    /// one layout the desktop matches, if exactly one does.
    private func activeLayout(forSetup setup: String, among usable: [Preset],
                              desktop: [IconSpot]) -> Preset? {
        let recorded = [ActiveLayouts.id(forSetup: setup), defaults.defaultPreset(forCategory: setup)]
            .compactMap { $0 }
        if let layout = recorded.lazy.compactMap({ id in usable.first { $0.id == id } }).first {
            return layout
        }
        let matching = usable.filter {
            DesktopChange.matches(layout: IconArrangement.onScreen($0.positions).map(Self.spot), desktop: desktop)
        }
        guard matching.count == 1 else { return nil }
        ActiveLayouts.set(matching[0].id, forSetup: setup)
        return matching[0]
    }

    private static func spot(_ p: IconPosition) -> IconSpot {
        IconSpot(name: p.name, x: p.x, y: p.y)
    }

    private static func position(_ s: IconSpot) -> IconPosition {
        IconPosition(name: s.name, x: s.x, y: s.y)
    }
}
