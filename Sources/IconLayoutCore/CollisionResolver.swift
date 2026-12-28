import Foundation

/// One desktop icon at a Finder `desktop position`.
public struct IconSpot: Equatable {
    public let name: String
    public let x: Double
    public let y: Double

    public init(name: String, x: Double, y: Double) {
        self.name = name
        self.x = x
        self.y = y
    }

    /// On none of `displays`, so no one can see it: Finder can leave an icon
    /// there when a display is unplugged. Never true when no display is known.
    public func isOffEvery(_ displays: [DesktopArea]) -> Bool {
        !displays.isEmpty && !displays.contains {
            x >= $0.minX && x <= $0.maxX && y >= $0.minY && y <= $0.maxY
        }
    }
}

/// The size of one icon slot on the desktop: icon, label and spacing.
public struct GridPitch: Equatable {
    public let width: Double
    public let height: Double

    public init(width: Double, height: Double) {
        self.width = width
        self.height = height
    }
}

extension GridPitch {
    /// The spacing of the grid this desktop's icons sit on, which follows the
    /// user's icon size, label size and Grid spacing: the smallest gap between
    /// neighbours that two or more gaps are whole multiples of, in a row
    /// (width) and in a column (height).
    /// Each falls back to `fallback` when the icons show no such gap, as on a
    /// desktop with only a few icons. `floor` is the icon size: no grid is
    /// tighter, so closer icons are stacked or placed by hand.
    public static func measured(from spots: [IconSpot], fallback: GridPitch, floor: Double) -> GridPitch {
        GridPitch(width: recurringGap(spots, along: \.x, across: \.y, floor: floor, near: fallback.width) ?? fallback.width,
                  height: recurringGap(spots, along: \.y, across: \.x, floor: floor, near: fallback.height) ?? fallback.height)
    }

    /// Gaps between neighbours on the same line. A gap of two empty slots
    /// still supports the one-slot spacing, so a sparse desktop isn't
    /// measured at double. Gaps under `floor` aren't a grid, and gaps over
    /// three times `guess` are space between groups.
    private static func recurringGap(_ spots: [IconSpot],
                                     along: KeyPath<IconSpot, Double>,
                                     across: KeyPath<IconSpot, Double>,
                                     floor: Double,
                                     near guess: Double) -> Double? {
        var gaps: [Double] = []
        for line in Dictionary(grouping: spots, by: { $0[keyPath: across].rounded() }).values {
            let values = line.map { $0[keyPath: along] }.sorted()
            for (a, b) in zip(values, values.dropFirst()) {
                let gap = (b - a).rounded()
                if gap >= floor, gap <= guess * 3 { gaps.append(gap) }
            }
        }
        return Set(gaps).sorted().first { slot in
            gaps.filter { abs($0 - ($0 / slot).rounded() * slot) <= 2 }.count >= 2
        }
    }
}

/// A rectangle in Finder desktop coordinates, y growing downwards.
public struct DesktopArea: Equatable {
    public let minX: Double
    public let minY: Double
    public let maxX: Double
    public let maxY: Double

    public init(minX: Double, minY: Double, maxX: Double, maxY: Double) {
        self.minX = minX
        self.minY = minY
        self.maxX = maxX
        self.maxY = maxY
    }
}

/// Decides where to move icons that a restore left on top of another icon.
///
/// A restore only moves the icons saved in the configuration. Anything added
/// to the desktop since keeps its place, and if a restored icon lands on that
/// place the two are drawn on top of each other. This finds those icons, and
/// any stacked on each other, and lines them up in the free slots the way
/// Finder places new files. Restored icons are never moved: the configuration
/// is what the user asked for. Icons off every display, where no one can see
/// them, get a free slot the same way.
public enum CollisionResolver {
    /// Two icons overlap when they are less than one slot apart on both axes.
    public static func overlaps(_ a: IconSpot, _ b: IconSpot, pitch: GridPitch) -> Bool {
        abs(a.x - b.x) < pitch.width && abs(a.y - b.y) < pitch.height
    }

    /// New positions for the icons in `others` that overlap a restored icon
    /// or another icon in `others`, and for every icon in `lost`. Of two
    /// stacked in `others`, the first by name stays.
    ///
    /// - Parameters:
    ///   - restored: where the configuration's icons ended up.
    ///   - others: every other icon on a display, where it is now.
    ///   - lost: icons off every display, which always move.
    ///   - area: the slot centres a moved icon may take, filled from the
    ///     top-right corner down each column, then the next column left, on
    ///     the grid the icons in it already sit on (up to half a slot outside
    ///     it, for the first row and column).
    /// - Returns: one entry per icon to move, in name order. An overlapping
    ///   icon with no free slot inside `area` is left where it is and omitted.
    public static func relocations(restored: [IconSpot],
                                   others: [IconSpot],
                                   lost: [IconSpot] = [],
                                   pitch: GridPitch,
                                   area: DesktopArea) -> [IconSpot] {
        guard pitch.width > 0, pitch.height > 0 else { return [] }

        // Slots already spoken for: every restored icon, every icon that is
        // staying put, and each new home as it is handed out.
        var occupied = restored
        var inTheWay: [IconSpot] = []
        // Sorted so the same desktop always resolves the same way.
        for icon in others.sorted(by: { $0.name < $1.name }) {
            if occupied.contains(where: { overlaps($0, icon, pitch: pitch) }) {
                inTheWay.append(icon)
            } else {
                occupied.append(icon)
            }
        }

        // Start at the grid line nearest the area's top-right corner, on the
        // grid the icons already in the area sit on, so a moved icon shares
        // their rows and columns. Finder's margins aren't half a slot.
        let inArea = (restored + others).filter {
            $0.x >= area.minX - pitch.width / 2 && $0.x <= area.maxX + pitch.width / 2
                && $0.y >= area.minY - pitch.height / 2 && $0.y <= area.maxY + pitch.height / 2
        }
        let startX = commonOffset(inArea.map(\.x), pitch: pitch.width)
            .map { $0 + ((area.maxX - $0) / pitch.width).rounded() * pitch.width } ?? area.maxX
        let startY = commonOffset(inArea.map(\.y), pitch: pitch.height)
            .map { $0 + ((area.minY - $0) / pitch.height).rounded() * pitch.height } ?? area.minY

        var moves: [IconSpot] = []
        for icon in (inTheWay + lost).sorted(by: { $0.name < $1.name }) {
            guard let slot = firstFreeSlot(for: icon.name, from: startX, startY, occupied: occupied,
                                           pitch: pitch, area: area)
            else { continue }
            moves.append(slot)
            occupied.append(slot)
        }
        return moves
    }

    /// Where on its grid most of these values sit: the remainder after
    /// dividing by `pitch` that occurs most often. Nil when there are none.
    private static func commonOffset(_ values: [Double], pitch: Double) -> Double? {
        let offsets = values.map { v -> Double in
            let r = (v - (v / pitch).rounded(.down) * pitch).rounded()
            return r >= pitch ? 0 : r
        }
        let counts = Dictionary(offsets.map { ($0, 1) }, uniquingKeysWith: +)
        // Ties go to the smaller offset, so the result is stable.
        return counts.max { ($0.value, -$0.key) < ($1.value, -$1.key) }?.key
    }

    /// Finder's order for a new file: from the top-right corner down each
    /// column, then the next column to the left.
    private static func firstFreeSlot(for name: String,
                                      from startX: Double, _ startY: Double,
                                      occupied: [IconSpot],
                                      pitch: GridPitch,
                                      area: DesktopArea) -> IconSpot? {
        for x in stride(from: startX, through: area.minX, by: -pitch.width) {
            for y in stride(from: startY, through: area.maxY, by: pitch.height) {
                let spot = IconSpot(name: name, x: x, y: y)
                if !occupied.contains(where: { overlaps($0, spot, pitch: pitch) }) {
                    return spot
                }
            }
        }
        return nil
    }
}
