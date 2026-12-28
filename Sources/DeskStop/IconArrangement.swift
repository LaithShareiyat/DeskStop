import AppKit
import IconLayoutCore

struct IconPosition: Codable {
    let name: String
    let x: Double
    let y: Double
}

struct SnapshotResult {
    /// Icons on a display: the desktop as the user sees it.
    let positions: [IconPosition]
    /// Icons off every display, where Finder can leave one when a display is
    /// unplugged. Never saved or compared: no one can see them there.
    let offscreen: [IconPosition]
    let settings: FinderDesktopSettings
}

struct RestoreResult {
    let attempted: Int
    let succeeded: Int
    /// Saved items that are no longer on the Desktop (deleted, renamed or
    /// moved away). Not included in `failed`.
    let missing: [String]
    /// Items that exist but Finder would not put where they were saved.
    let failed: [(name: String, reason: String)]
    /// Icons not in the configuration that a restored icon or another such
    /// icon sat on, and that were moved to the first free slot.
    let movedAside: [String]
    /// Icons that were off every display, moved to the first free slot.
    let broughtBack: [String]
    let settings: FinderDesktopSettings

    /// Every item that did not end up where it was saved.
    var hasProblems: Bool { !missing.isEmpty || !failed.isEmpty }

    /// Every item that did not end up where it was saved, missing first.
    var problemNames: [String] { missing + failed.map(\.name) }

    /// "Couldn't restore “Projects”" — a notification or alert title
    /// naming what went wrong. Nil when nothing did.
    var problemTitle: String? {
        hasProblems ? "Couldn't restore \(Self.quotedList(problemNames))" : nil
    }

    /// Short sentences for a notification or dialog, naming the items
    /// involved. Empty when there is nothing to report.
    var notes: [String] {
        var lines: [String] = []
        if !missing.isEmpty {
            let verb = missing.count == 1 ? "is" : "are"
            lines.append("\(Self.quotedList(missing)) \(verb) no longer on the desktop.")
        }
        if !failed.isEmpty {
            lines.append("Finder wouldn't move \(Self.quotedList(failed.map(\.name))).")
        }
        if !movedAside.isEmpty {
            lines.append("Moved \(Self.quotedList(movedAside)) out of the way.")
        }
        if !broughtBack.isEmpty {
            lines.append("Moved \(Self.quotedList(broughtBack)) back on screen.")
        }
        return lines
    }

    /// “A”, “B” and “C”, or “A”, “B”, “C” and 4 more.
    static func quotedList(_ names: [String], limit: Int = 3) -> String {
        let quoted = names.prefix(limit).map { "\u{201C}\($0)\u{201D}" }
        if names.count > limit {
            return quoted.joined(separator: ", ") + " and \(names.count - limit) more"
        }
        if quoted.count <= 1 { return quoted.first ?? "" }
        return quoted.dropLast().joined(separator: ", ") + " and " + quoted.last!
    }
}

enum IconArrangement {
    // Field/row separators for the AppleScript output: ASCII unit and record
    // separators can't appear in a filename (the script binds the same as
    // `fs`/`rs`).
    private static let fieldSep: Character = "\u{1F}"
    private static let rowSep: Character = "\u{1E}"

    // MARK: - Snapshot

    static func snapshot() throws -> SnapshotResult {
        // Read `desktop position` (the rendered, multi-monitor-aware location), not
        // `position` (an internal cache that can diverge).
        let script = """
        set fs to character id 31
        set rs to character id 30
        set rows to ""
        tell application "Finder"
            set n to count items of desktop
            repeat with i from 1 to n
                set theItem to item i of desktop
                try
                    set p to missing value
                    try
                        set p to desktop position of theItem
                    end try
                    if p is missing value then
                        set p to position of theItem
                    end if
                    set rows to rows & (name of theItem) & fs & (item 1 of p) & fs & (item 2 of p) & rs
                end try
            end repeat
        end tell
        return rows
        """
        let raw = try runAppleScript(script)
        let displays = displayAreas()
        var positions: [IconPosition] = []
        var offscreen: [IconPosition] = []
        for p in parsePositions(raw) {
            if spot(p).isOffEvery(displays) { offscreen.append(p) } else { positions.append(p) }
        }
        return SnapshotResult(positions: positions, offscreen: offscreen,
                              settings: FinderSettings.read())
    }

    // MARK: - Restore

    /// Restores a layout's icons and records it as the layout in use, so
    /// later desktop changes are measured against it.
    static func restore(_ preset: Preset) throws -> RestoreResult {
        let result = try restore(positions: preset.positions)
        if result.failed.isEmpty {
            DesktopWatcher.layoutInUse(preset.id, setupKey: preset.categoryKey)
        } else {
            // Icons Finder wouldn't move are not the user's change: record the
            // layout, but track it only once its icons are back in place.
            ActiveLayouts.set(preset.id, forSetup: preset.categoryKey)
        }
        return result
    }

    static func restore(positions: [IconPosition]) throws -> RestoreResult {
        // Before the first move, so the watcher never mistakes this for the user.
        DesktopWatcher.desktopRewritten()
        let shown = onScreen(positions)
        let written = try write(shown)
        // An all-missing restore has put nothing on top of anything.
        let tidied = clearOverlaps(restoredNames: written.succeeded.isEmpty ? [] : Set(shown.map(\.name)))
        return RestoreResult(
            attempted: shown.count,
            succeeded: written.succeeded.count,
            missing: written.missing,
            failed: written.failed,
            movedAside: tidied.movedAside,
            broughtBack: tidied.broughtBack,
            settings: FinderSettings.read()
        )
    }

    private struct WriteResult {
        var succeeded: [String] = []
        var missing: [String] = []
        var failed: [(name: String, reason: String)] = []
    }

    /// Sets each item's `desktop position` and reads it back.
    private static func write(_ positions: [IconPosition]) throws -> WriteResult {
        var setLines: [String] = []
        for p in positions {
            let escaped = escapeForAppleScript(p.name)
            let wantX = Int(p.x)
            let wantY = Int(p.y)
            // Write `desktop position`, falling back to `position` for items that don't
            // support it. A vanished item is reported MISSING, not "couldn't be moved".
            setLines.append("""
            if not (exists item "\(escaped)" of desktop) then
                set resultLog to resultLog & "MISSING" & fs & "\(escaped)" & rs
            else
                try
                    try
                        set desktop position of (item "\(escaped)" of desktop) to {\(wantX), \(wantY)}
                    on error
                        set position of (item "\(escaped)" of desktop) to {\(wantX), \(wantY)}
                    end try
                    set actualP to missing value
                    try
                        set actualP to desktop position of (item "\(escaped)" of desktop)
                    end try
                    if actualP is missing value then
                        set actualP to position of (item "\(escaped)" of desktop)
                    end if
                    set ax to item 1 of actualP
                    set ay to item 2 of actualP
                    if ax = \(wantX) and ay = \(wantY) then
                        set resultLog to resultLog & "OK" & fs & "\(escaped)" & rs
                    else
                        set resultLog to resultLog & "MISMATCH" & fs & "\(escaped)" & fs & "want \(wantX),\(wantY) got " & (ax as text) & "," & (ay as text) & rs
                    end if
                on error errMsg
                    set resultLog to resultLog & "ERR" & fs & "\(escaped)" & fs & errMsg & rs
                end try
            end if
            """)
        }

        let script = """
        set fs to character id 31
        set rs to character id 30
        set resultLog to ""
        tell application "Finder"
        \(setLines.joined(separator: "\n"))
        end tell
        return resultLog
        """

        let raw = try runAppleScript(script)
        var result = WriteResult()
        for line in raw.split(separator: rowSep) {
            let cols = line.split(separator: fieldSep, omittingEmptySubsequences: false)
            guard cols.count >= 2 else { continue }
            let name = String(cols[1])
            switch cols[0] {
            case "OK":
                result.succeeded.append(name)
            case "MISSING":
                result.missing.append(name)
            case "MISMATCH":
                let reason = cols.count >= 3 ? "Finder accepted the change but didn't apply it (\(cols[2]))" : "snap/clamp"
                result.failed.append((name: name, reason: reason))
            case "ERR":
                let reason = cols.count >= 3 ? String(cols[2]) : "unknown"
                result.failed.append((name: name, reason: reason))
            default:
                break
            }
        }
        return result
    }

    /// The saved spots on a display. One off every display would hide the
    /// icon, so a restore places it like an unsaved one instead, and changes
    /// are tracked as if it weren't saved.
    static func onScreen(_ positions: [IconPosition]) -> [IconPosition] {
        let displays = displayAreas()
        return positions.filter { !spot($0).isOffEvery(displays) }
    }

    // MARK: - Overlaps

    /// Moves icons off every display to free slots on the main display, the
    /// way Finder places new files, and returns their names.
    static func bringBackLost() -> [String] {
        clearOverlaps(restoredNames: []).broughtBack
    }

    /// Moves icons that are not in the configuration out from under the
    /// restored ones, and apart where they're stacked on each other, lining
    /// them up the way Finder places new files. Icons off every display get
    /// a free slot too; with nothing restored, only they move. Best effort: a
    /// failure here is logged and the restore still counts, since every
    /// saved icon is already in place.
    /// Undo covers this too: every restore stashes the whole desktop first.
    private static func clearOverlaps(restoredNames: Set<String>) -> (movedAside: [String], broughtBack: [String]) {
        do {
            let snap = try snapshot()
            let spots = snap.positions.map(spot)
            let lost = snap.offscreen.map(spot)
            let restored = restoredNames.isEmpty ? spots : spots.filter { restoredNames.contains($0.name) }
            let others = restoredNames.isEmpty ? [] : spots.filter { !restoredNames.contains($0.name) }
            guard !lost.isEmpty || (!restored.isEmpty && !others.isEmpty) else { return ([], []) }

            let finder = FinderSettings.readIconLayout()
            let pitch = GridPitch.measured(from: spots, fallback: finder.pitch, floor: finder.iconSize)
            guard let area = mainDisplayArea(pitch: pitch) else { return ([], []) }
            let moves = CollisionResolver.relocations(restored: restored, others: others, lost: lost,
                                                      pitch: pitch, area: area)
            guard !moves.isEmpty else { return ([], []) }

            let written = try write(moves.map { IconPosition(name: $0.name, x: $0.x, y: $0.y) })
            // A MISMATCH here means Finder snapped the icon to its grid,
            // which still moved it off the restored one.
            let moved = written.succeeded + written.failed
                .filter { $0.reason.hasPrefix("Finder accepted") }
                .map(\.name)
            let lostNames = Set(lost.map(\.name))
            NSLog("DeskStop moved \(moved.count) overlapping or off-screen icon(s): \(moved)")
            return (moved.filter { !lostNames.contains($0) }, moved.filter { lostNames.contains($0) })
        } catch {
            NSLog("DeskStop couldn't clear overlapping icons: \(error)")
            return ([], [])
        }
    }

    /// Every display the desktop spans, in Finder's desktop coordinates:
    /// CoreGraphics' global space, from the main display's top-left with y
    /// growing down. Active, not online: a monitor that's switched off can
    /// stay online, reporting another display's bounds.
    private static func displayAreas() -> [DesktopArea] {
        DisplayIdentity.activeDisplayIDs().map {
            let b = CGDisplayBounds($0)
            return DesktopArea(minX: b.minX, minY: b.minY, maxX: b.maxX, maxY: b.maxY)
        }
    }

    private static func spot(_ p: IconPosition) -> IconSpot {
        IconSpot(name: p.name, x: p.x, y: p.y)
    }

    /// Where a moved icon may go: the main display below the menu bar and
    /// clear of the Dock, half a slot in from the edges, where Finder puts
    /// new files. Finder's desktop coordinates start at the main display's
    /// top-left, with y growing down.
    private static func mainDisplayArea(pitch: GridPitch) -> DesktopArea? {
        guard let main = NSScreen.screens.first else { return nil }
        let visible = main.visibleFrame
        return DesktopArea(minX: visible.minX + pitch.width / 2,
                           minY: main.frame.maxY - visible.maxY + pitch.height / 2,
                           maxX: visible.maxX - pitch.width / 2,
                           maxY: main.frame.maxY - visible.minY - pitch.height / 2)
    }

    // MARK: - Drift detection

    /// Reads current desktop positions and returns the subset of `expected`
    /// whose live position doesn't match — candidates for an iCloud override.
    static func findDrifted(against expected: [IconPosition]) -> [IconPosition] {
        guard let snap = try? snapshot() else { return [] }
        var actual: [String: (Int, Int)] = [:]
        for p in snap.positions {
            actual[p.name] = (Int(p.x), Int(p.y))
        }
        return expected.filter { exp in
            guard let (x, y) = actual[exp.name] else { return false }
            return x != Int(exp.x) || y != Int(exp.y)
        }
    }

    // MARK: - AppleScript helpers

    private static func runAppleScript(_ source: String) throws -> String {
        guard let script = NSAppleScript(source: source) else {
            throw NSError(domain: "DeskStop.AppleScript", code: -1,
                          userInfo: [NSLocalizedDescriptionKey: "Failed to compile AppleScript"])
        }
        var errorDict: NSDictionary?
        let result = script.executeAndReturnError(&errorDict)
        if let err = errorDict {
            var info = err as? [String: Any] ?? [:]
            // -1743: the user hasn't allowed DeskStop to control Finder.
            info[NSLocalizedDescriptionKey] = err[NSAppleScript.errorNumber] as? Int == -1743
                ? "DeskStop isn't allowed to control Finder. Turn on Finder access in Settings › Permissions."
                : err[NSAppleScript.errorMessage] as? String ?? "Finder returned an error."
            throw NSError(domain: "DeskStop.AppleScript", code: -2, userInfo: info)
        }
        return result.stringValue ?? ""
    }

    private static func parsePositions(_ raw: String) -> [IconPosition] {
        raw.split(separator: rowSep).compactMap { line in
            let parts = line.split(separator: fieldSep, omittingEmptySubsequences: false)
            guard parts.count == 3,
                  let x = Double(parts[1]),
                  let y = Double(parts[2]) else { return nil }
            return IconPosition(name: String(parts[0]), x: x, y: y)
        }
    }

    /// Escapes a Finder item name for embedding in an AppleScript string
    /// literal. Beyond quote/backslash (injection safety), newlines and tabs
    /// are escaped because a literal newline is a syntax error inside an
    /// AppleScript string and would break the generated script.
    private static func escapeForAppleScript(_ name: String) -> String {
        name.replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
            .replacingOccurrences(of: "\r", with: "\\r")
            .replacingOccurrences(of: "\n", with: "\\n")
            .replacingOccurrences(of: "\t", with: "\\t")
    }
}
