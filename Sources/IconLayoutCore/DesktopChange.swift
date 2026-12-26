import Foundation

/// Compares desktop snapshots, to tell when the user has changed the desktop
/// since it last matched a saved layout.
public enum DesktopChange {
    /// Finder reports whole points; anything closer is the same spot.
    public static let tolerance: Double = 1

    /// An icon moved, or was added, removed or renamed. Duplicate names
    /// (two volumes called "Untitled") are compared by position.
    public static func differs(_ a: [IconSpot], _ b: [IconSpot]) -> Bool {
        guard a.count == b.count else { return true }
        return zip(a.sorted(by: order), b.sorted(by: order)).contains { x, y in
            x.name != y.name || !near(x, y)
        }
    }

    /// Every saved icon still on the desktop sits where the layout puts it,
    /// and at least one is there. Added and missing files don't count.
    public static func matches(layout: [IconSpot], desktop: [IconSpot]) -> Bool {
        let byName = Dictionary(grouping: desktop, by: \.name)
        let common = layout.filter { byName[$0.name] != nil }
        guard !common.isEmpty else { return false }
        return common.allSatisfy { saved in byName[saved.name]!.contains { near($0, saved) } }
    }

    /// A snapshot that is empty, or has lost more than half of a baseline of
    /// four or more icons at once: more likely Finder relaunching or iCloud
    /// still syncing than the user. Never saved without asking.
    public static func isSuspiciousLoss(baseline: [IconSpot], current: [IconSpot]) -> Bool {
        if current.isEmpty { return !baseline.isEmpty }
        guard baseline.count >= 4 else { return false }
        let remaining = Set(current.map(\.name))
        let lost = baseline.filter { !remaining.contains($0.name) }.count
        return lost * 2 > baseline.count
    }

    private static func near(_ a: IconSpot, _ b: IconSpot) -> Bool {
        abs(a.x - b.x) <= tolerance && abs(a.y - b.y) <= tolerance
    }

    private static func order(_ a: IconSpot, _ b: IconSpot) -> Bool {
        (a.name, a.x, a.y) < (b.name, b.x, b.y)
    }
}

/// Decides what each desktop snapshot means for the layout in use: nothing,
/// a change to wait out, an update to save, or one to ask about.
///
/// It compares with a baseline: the layout as saved, so a file added while
/// tracking was paused still reaches the layout. With no baseline (after a
/// display change, say) it waits until the layout's icons are back where it
/// saved them, or the desktop is exactly as it last saw it while tracking, so
/// an undock pile is never saved over a good layout.
public struct LayoutSync: Equatable {
    /// The display setup and layout a baseline belongs to.
    public struct Key: Equatable {
        public let setup: String
        public let layout: String

        public init(setup: String, layout: String) {
            self.setup = setup
            self.layout = layout
        }
    }

    public enum Step: Equatable {
        /// Nothing to do.
        case idle
        /// The desktop matches the layout again; changes are tracked from now.
        case armed
        /// The desktop changed. Check again shortly, and act only if it has
        /// stopped changing.
        case waitToConfirm
        /// Save this desktop into the layout, then `rebase` on it.
        case update([IconSpot])
        /// Ask the user whether to save this desktop into the layout.
        case ask([IconSpot])
        /// The desktop is back to the baseline: take back the question.
        case withdrawAsk
    }

    private var baseline: [IconSpot]?
    private var key: Key?
    /// A change seen once, waiting for the next check to confirm it.
    private var candidate: [IconSpot]?
    /// The desktop the user was last asked about.
    private var asked: [IconSpot]?
    /// The desktop at the last check while tracking, and what it was tracked
    /// against. Still exactly like this after tracking stopped (a wake, a mode
    /// change, a relaunch), nothing has re-laid it out, so its differences
    /// from the layout are still the user's.
    private var lastSeen: [IconSpot]?
    private var lastSeenKey: Key?

    public init() {}

    public var isArmed: Bool { baseline != nil }

    /// Changes to the layout `key` names are being tracked right now. A
    /// question asked earlier is only safe to act on while this holds.
    public func isTracking(_ key: Key) -> Bool {
        baseline != nil && self.key == key
    }

    /// The desktop the user was asked about, while that question still holds.
    /// Update saves exactly this, never a desktop the user hasn't seen asked about.
    public func pendingQuestion(_ key: Key) -> [IconSpot]? {
        isTracking(key) ? asked : nil
    }

    /// The last desktop seen while tracking, to keep across a relaunch.
    public var memory: (desktop: [IconSpot], key: Key)? {
        guard let lastSeen, let lastSeenKey else { return nil }
        return (lastSeen, lastSeenKey)
    }

    /// Restore `memory` from an earlier run.
    public mutating func recall(_ desktop: [IconSpot], key: Key) {
        lastSeen = desktop
        lastSeenKey = key
    }

    /// Stop tracking until the desktop matches the layout, or is back as last
    /// seen. Keeps `asked`, so a question already on screen isn't asked twice.
    public mutating func forget() {
        baseline = nil
        candidate = nil
    }

    /// The question was taken back, or the mode changed: judge the desktop
    /// afresh at the next check, asking again if it still differs.
    public mutating func reconsider() {
        candidate = nil
        asked = nil
    }

    /// The desktop or the layouts were rewritten (a restore, an undo, an
    /// import): nothing from before still holds.
    public mutating func reset() {
        self = LayoutSync()
    }

    /// Track changes from `layout`, the positions the layout `key` names now
    /// holds: it was just restored, saved or updated.
    public mutating func rebase(_ layout: [IconSpot], key: Key) {
        baseline = layout
        self.key = key
        candidate = nil
        asked = nil
    }

    public mutating func observe(_ desktop: [IconSpot], layout: [IconSpot],
                                 key: Key, automatic: Bool) -> Step {
        if key != self.key {
            forget()
            asked = nil
            self.key = key
        }
        // Every check while tracking, whatever it returns.
        defer {
            if baseline != nil {
                lastSeen = desktop
                lastSeenKey = key
            }
        }
        if baseline == nil {
            let asLastSeen = lastSeenKey == key && lastSeen.map { !DesktopChange.differs($0, desktop) } == true
            guard asLastSeen || DesktopChange.matches(layout: layout, desktop: desktop) else { return .idle }
            // Keeps `asked`: re-arming must not repeat a question already asked.
            baseline = layout
            if !DesktopChange.differs(layout, desktop) { return .armed }
        }
        guard let baseline else { return .idle }
        guard DesktopChange.differs(baseline, desktop) else {
            candidate = nil
            if asked != nil {
                asked = nil
                return .withdrawAsk
            }
            return .idle
        }
        if let asked, !DesktopChange.differs(asked, desktop) { return .idle }
        if candidate.map({ DesktopChange.differs($0, desktop) }) ?? true {
            candidate = desktop
            return .waitToConfirm
        }
        candidate = nil
        if automatic && !DesktopChange.isSuspiciousLoss(baseline: baseline, current: desktop) {
            return .update(desktop)
        }
        asked = desktop
        return .ask(desktop)
    }
}
