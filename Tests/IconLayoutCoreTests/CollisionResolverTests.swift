import XCTest
@testable import IconLayoutCore

final class CollisionResolverTests: XCTestCase {
    private let pitch = GridPitch(width: 100, height: 100)
    private let area = DesktopArea(minX: 0, minY: 0, maxX: 1000, maxY: 1000)

    private func spot(_ name: String, _ x: Double, _ y: Double) -> IconSpot {
        IconSpot(name: name, x: x, y: y)
    }

    func testNoOverlapMovesNothing() {
        let moves = CollisionResolver.relocations(
            restored: [spot("A", 500, 500)],
            others: [spot("New", 700, 500)],
            pitch: pitch, area: area)
        XCTAssertEqual(moves, [])
    }

    func testIconsOneSlotApartDoNotOverlap() {
        XCTAssertFalse(CollisionResolver.overlaps(spot("A", 500, 500), spot("B", 600, 500), pitch: pitch))
        XCTAssertTrue(CollisionResolver.overlaps(spot("A", 500, 500), spot("B", 560, 530), pitch: pitch))
    }

    func testOverlappingIconMovesToTheTopRightSlot() {
        // Where Finder puts a new file: the area's top-right corner.
        let moves = CollisionResolver.relocations(
            restored: [spot("A", 500, 500)],
            others: [spot("New", 500, 500)],
            pitch: pitch, area: area)
        XCTAssertEqual(moves, [spot("New", 1000, 0)])
    }

    func testSkipsOccupiedSlotsDownTheColumn() {
        let moves = CollisionResolver.relocations(
            restored: [spot("A", 1000, 0), spot("B", 1000, 100)],
            others: [spot("New", 1000, 0)],
            pitch: pitch, area: area)
        XCTAssertEqual(moves, [spot("New", 1000, 200)])
    }

    func testFullColumnMovesOneColumnLeft() {
        let short = DesktopArea(minX: 0, minY: 0, maxX: 1000, maxY: 200)
        let column = [spot("A", 1000, 0), spot("B", 1000, 100), spot("C", 1000, 200)]
        let moves = CollisionResolver.relocations(
            restored: column,
            others: [spot("New", 1000, 100)],
            pitch: pitch, area: short)
        XCTAssertEqual(moves, [spot("New", 900, 0)])
    }

    func testIconsThatStayPutAlsoBlockSlots() {
        let moves = CollisionResolver.relocations(
            restored: [spot("A", 500, 500)],
            others: [spot("New", 500, 500), spot("Old", 1000, 0)],
            pitch: pitch, area: area)
        XCTAssertEqual(moves, [spot("New", 1000, 100)])
    }

    func testCollidingIconsLineUpInNameOrder() {
        let moves = CollisionResolver.relocations(
            restored: [spot("A", 500, 500)],
            others: [spot("New2", 510, 505), spot("New1", 500, 500)],
            pitch: pitch, area: area)
        XCTAssertEqual(moves, [spot("New1", 1000, 0), spot("New2", 1000, 100)])
    }

    func testFullDesktopLeavesTheIconWhereItIs() {
        let tiny = DesktopArea(minX: 500, minY: 500, maxX: 500, maxY: 500)
        let moves = CollisionResolver.relocations(
            restored: [spot("A", 500, 500)],
            others: [spot("New", 500, 500)],
            pitch: pitch, area: tiny)
        XCTAssertEqual(moves, [])
    }

    func testSlotsLineUpWithTheGridTheIconsSitOn() {
        // Finder's grid here starts 40 in from the right and 30 down, not at
        // the area's corner: the moved icon joins that column and its rows.
        let restored = [spot("A", 960, 30), spot("B", 960, 130), spot("C", 860, 30)]
        let moves = CollisionResolver.relocations(
            restored: restored,
            others: [spot("New", 960, 30)],
            pitch: pitch, area: area)
        XCTAssertEqual(moves, [spot("New", 960, 230)])
    }

    func testJoinsTheColumnOnARealLaptopDesktop() {
        // A 1512 × 982 display: menu bar 38, Dock 70, Finder's grid 88 × 106
        // with its first slot at (1464, 82), above the half-slot inset.
        let laptop = DesktopArea(minX: 44, minY: 91, maxX: 1468, maxY: 859)
        let grid = GridPitch(width: 88, height: 106)
        let restored = [1464.0, 1376].flatMap { x in
            stride(from: 82.0, through: 718, by: 106).map { spot("\(x),\($0)", x, $0) }
        }
        let moves = CollisionResolver.relocations(
            restored: restored,
            others: [spot("untitled folder", 1464, 82), spot("untitled folder 2", 1464, 82)],
            pitch: grid, area: laptop)
        XCTAssertEqual(moves, [spot("untitled folder", 1464, 824), spot("untitled folder 2", 1376, 824)])
    }

    func testUnsavedIconsOnTopOfEachOtherAreSeparated() {
        // One of the pair stays; the other goes to the first free slot.
        let moves = CollisionResolver.relocations(
            restored: [spot("A", 100, 100)],
            others: [spot("X", 500, 500), spot("Y", 500, 500)],
            pitch: pitch, area: area)
        XCTAssertEqual(moves, [spot("Y", 1000, 0)])
    }

    // MARK: - Off every display

    // Finder's coordinates for a laptop alone, and docked with a 5K display
    // (main) and a portrait display to its left.
    private let laptopAlone = [DesktopArea(minX: 0, minY: 0, maxX: 1512, maxY: 982)]
    private let docked = [DesktopArea(minX: 0, minY: 0, maxX: 2560, maxY: 1440),
                          DesktopArea(minX: -1440, minY: -578, maxX: 0, maxY: 1982),
                          DesktopArea(minX: 2560, minY: 359, maxX: 4072, maxY: 1341)]

    func testIconFinderLeftAboveTheLaptopIsOffEveryDisplay() {
        // Unplugging the portrait display, Finder kept the icon's distance from
        // the bottom-right corner, which is above the top of the laptop.
        XCTAssertTrue(spot("PDF", 1468, -189).isOffEvery(laptopAlone))
        XCTAssertFalse(spot("PDF", 1464, 82).isOffEvery(laptopAlone))
    }

    func testIconOnASideDisplayIsOnScreen() {
        XCTAssertFalse(spot("PDF", -44, 811).isOffEvery(docked))
        XCTAssertTrue(spot("PDF", 1468, -189).isOffEvery(docked))
    }

    func testNothingIsOffWhenNoDisplayIsKnown() {
        XCTAssertFalse(spot("PDF", 1468, -189).isOffEvery([]))
    }

    func testIconOffEveryDisplayTakesTheFirstFreeSlot() {
        let laptop = DesktopArea(minX: 44, minY: 91, maxX: 1468, maxY: 859)
        let column = stride(from: 82.0, through: 718, by: 106).map { spot("\($0)", 1464, $0) }
        let moves = CollisionResolver.relocations(
            restored: column, others: [], lost: [spot("PDF", 1468, -189)],
            pitch: GridPitch(width: 88, height: 106), area: laptop)
        XCTAssertEqual(moves, [spot("PDF", 1464, 824)])
    }

    func testLostAndOverlappingIconsLineUpInNameOrder() {
        let moves = CollisionResolver.relocations(
            restored: [spot("A", 1000, 0)],
            others: [spot("C", 1000, 0)],
            lost: [spot("B", 5000, 5000)],
            pitch: pitch, area: area)
        XCTAssertEqual(moves, [spot("B", 1000, 100), spot("C", 1000, 200)])
    }

    // MARK: - Measured grid

    private let guess = GridPitch(width: 80, height: 100)

    func testMeasuresTheGridTheIconsSitOn() {
        let icons = [spot("A", 1000, 69), spot("B", 1000, 175), spot("C", 1000, 281),
                     spot("D", 912, 69), spot("E", 824, 69), spot("F", 912, 175)]
        XCTAssertEqual(GridPitch.measured(from: icons, fallback: guess, floor: 64), GridPitch(width: 88, height: 106))
    }

    func testFallsBackWhenNoGapRecurs() {
        let icons = [spot("A", 1000, 69), spot("B", 1000, 175), spot("C", 912, 69)]
        XCTAssertEqual(GridPitch.measured(from: icons, fallback: guess, floor: 64), guess)
        XCTAssertEqual(GridPitch.measured(from: [], fallback: guess, floor: 64), guess)
    }

    func testSmallestRecurringGapWins() {
        // Gaps of one slot and of two slots, in one column.
        let icons = [0, 106, 212, 424, 636].map { spot("y\($0)", 1000, Double($0)) }
        XCTAssertEqual(GridPitch.measured(from: icons, fallback: guess, floor: 64).height, 106)
    }

    func testStackedIconsAreNotAGrid() {
        // A pile after an undock: icons a few points apart are not the spacing.
        let pile = (0..<5).map { spot("p\($0)", 1000 + Double($0) * 4, 69) }
        XCTAssertEqual(GridPitch.measured(from: pile, fallback: guess, floor: 64), guess)
    }

    func testSparseColumnStillMeasuresOneSlot() {
        // One gap of one slot, two of two slots: the grid is still one slot.
        let icons = [82, 188, 400, 612].map { spot("y\($0)", 1464, Double($0)) }
        XCTAssertEqual(GridPitch.measured(from: icons, fallback: guess, floor: 64).height, 106)
    }

    func testHalfSlotGapIsNotTheGrid() {
        // Two icons placed by hand half a slot apart don't make a finer grid.
        let icons = [0, 53, 159, 265].map { spot("y\($0)", 1000, Double($0)) }
        XCTAssertEqual(GridPitch.measured(from: icons, fallback: guess, floor: 64).height, 106)
    }

    func testRowsShorterThanTheFallbackAreMeasured() {
        // 32 pt icons with labels on the right: rows 40 apart, far under the
        // fallback's height, which assumes labels below the icons.
        let icons = [0, 40, 80, 120].map { spot("y\($0)", 1000, Double($0)) }
        let fallback = GridPitch(width: 48, height: 66)
        XCTAssertEqual(GridPitch.measured(from: icons, fallback: fallback, floor: 32).height, 40)
    }
}
