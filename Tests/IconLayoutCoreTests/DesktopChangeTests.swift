import XCTest
@testable import IconLayoutCore

final class DesktopChangeTests: XCTestCase {
    private let key = LayoutSync.Key(setup: "A", layout: "L")

    private func s(_ name: String, _ x: Double, _ y: Double) -> IconSpot {
        IconSpot(name: name, x: x, y: y)
    }

    private var d0: [IconSpot] { [s("a", 0, 0), s("b", 100, 0)] }
    private var d1: [IconSpot] { [s("a", 0, 0), s("b", 200, 0)] }
    private var d2: [IconSpot] { [s("a", 0, 0), s("b", 300, 0)] }

    // MARK: - Diff

    func testSameDesktopDoesNotDiffer() {
        XCTAssertFalse(DesktopChange.differs([s("a", 0, 0)], [s("a", 0.5, 0)]))
    }

    func testMoveAddRemoveDiffer() {
        XCTAssertTrue(DesktopChange.differs([s("a", 0, 0)], [s("a", 2, 0)]))
        XCTAssertTrue(DesktopChange.differs([s("a", 0, 0)], [s("a", 0, 0), s("new", 50, 50)]))
        XCTAssertTrue(DesktopChange.differs([s("a", 0, 0), s("gone", 50, 50)], [s("a", 0, 0)]))
    }

    func testRenameDiffers() {
        XCTAssertTrue(DesktopChange.differs([s("a", 0, 0)], [s("b", 0, 0)]))
    }

    // MARK: - Match

    func testMatchesIgnoresAddedAndMissing() {
        XCTAssertTrue(DesktopChange.matches(layout: [s("a", 0, 0), s("b", 100, 0)],
                                            desktop: [s("a", 0, 0), s("c", 50, 50)]))
    }

    func testMatchFailsWhenSavedIconMoved() {
        XCTAssertFalse(DesktopChange.matches(layout: [s("a", 0, 0), s("b", 100, 0)],
                                             desktop: [s("a", 0, 0), s("b", 300, 0)]))
    }

    func testMatchNeedsOneCommonIcon() {
        XCTAssertFalse(DesktopChange.matches(layout: [s("a", 0, 0)], desktop: [s("c", 0, 0)]))
        XCTAssertFalse(DesktopChange.matches(layout: [], desktop: [s("c", 0, 0)]))
    }

    func testDuplicateNamesDoNotCrash() {
        let twins = [s("Untitled", 0, 0), s("Untitled", 100, 0)]
        XCTAssertFalse(DesktopChange.differs(twins, twins))
        XCTAssertTrue(DesktopChange.matches(layout: twins, desktop: twins))
    }

    // MARK: - Loss guard

    func testSuspiciousLoss() {
        let four = [s("a", 0, 0), s("b", 1, 0), s("c", 2, 0), s("d", 3, 0)]
        XCTAssertTrue(DesktopChange.isSuspiciousLoss(baseline: four, current: [s("a", 0, 0)]))
        XCTAssertTrue(DesktopChange.isSuspiciousLoss(baseline: four, current: []))
        XCTAssertFalse(DesktopChange.isSuspiciousLoss(baseline: Array(four.prefix(3)), current: [s("a", 0, 0)]))
        XCTAssertFalse(DesktopChange.isSuspiciousLoss(baseline: four, current: Array(four.prefix(2))))
    }

    // MARK: - LayoutSync

    func testPileDoesNotArm() {
        var sync = LayoutSync()
        let pile = [s("a", 0, 0), s("b", 0, 0)]
        XCTAssertEqual(sync.observe(pile, layout: d0, key: key, automatic: true), .idle)
        XCTAssertFalse(sync.isArmed)
    }

    func testMatchArms() {
        var sync = LayoutSync()
        XCTAssertEqual(sync.observe(d0, layout: d0, key: key, automatic: true), .armed)
        XCTAssertTrue(sync.isArmed)
    }

    func testFileAddedBeforeArmingIsAChange() {
        // Added while tracking was paused (undocked, say): the saved icons are
        // in place, so it arms, but the layout still lacks the new file.
        var sync = LayoutSync()
        let withNew = d0 + [s("new", 500, 500)]
        XCTAssertEqual(sync.observe(withNew, layout: d0, key: key, automatic: true), .waitToConfirm)
        XCTAssertTrue(sync.isArmed)
        XCTAssertEqual(sync.observe(withNew, layout: d0, key: key, automatic: true), .update(withNew))
    }

    func testReArmDoesNotReAskSameDesktop() {
        var sync = LayoutSync()
        let withNew = d0 + [s("new", 500, 500)]
        _ = sync.observe(withNew, layout: d0, key: key, automatic: false)
        XCTAssertEqual(sync.observe(withNew, layout: d0, key: key, automatic: false), .ask(withNew))
        sync.forget()
        XCTAssertEqual(sync.observe(withNew, layout: d0, key: key, automatic: false), .idle)
    }

    func testUnchangedDesktopIsIdle() {
        var sync = LayoutSync()
        sync.rebase(d0, key: key)
        XCTAssertEqual(sync.observe(d0, layout: d0, key: key, automatic: true), .idle)
    }

    func testChangeWaitsThenUpdates() {
        var sync = LayoutSync()
        sync.rebase(d0, key: key)
        XCTAssertEqual(sync.observe(d1, layout: d0, key: key, automatic: true), .waitToConfirm)
        XCTAssertEqual(sync.observe(d1, layout: d0, key: key, automatic: true), .update(d1))
    }

    func testChangeStillMovingWaitsAgain() {
        var sync = LayoutSync()
        sync.rebase(d0, key: key)
        XCTAssertEqual(sync.observe(d1, layout: d0, key: key, automatic: true), .waitToConfirm)
        XCTAssertEqual(sync.observe(d2, layout: d0, key: key, automatic: true), .waitToConfirm)
    }

    func testAskedOnceForSameDesktop() {
        var sync = LayoutSync()
        sync.rebase(d0, key: key)
        XCTAssertEqual(sync.observe(d1, layout: d0, key: key, automatic: false), .waitToConfirm)
        XCTAssertEqual(sync.observe(d1, layout: d0, key: key, automatic: false), .ask(d1))
        XCTAssertEqual(sync.observe(d1, layout: d0, key: key, automatic: false), .idle)
        XCTAssertEqual(sync.observe(d1, layout: d0, key: key, automatic: false), .idle)
    }

    func testNewChangeAfterAskAsksAgain() {
        var sync = LayoutSync()
        sync.rebase(d0, key: key)
        _ = sync.observe(d1, layout: d0, key: key, automatic: false)
        XCTAssertEqual(sync.observe(d1, layout: d0, key: key, automatic: false), .ask(d1))
        XCTAssertEqual(sync.observe(d2, layout: d0, key: key, automatic: false), .waitToConfirm)
        XCTAssertEqual(sync.observe(d2, layout: d0, key: key, automatic: false), .ask(d2))
    }

    func testReturnToBaselineWithdrawsAsk() {
        var sync = LayoutSync()
        sync.rebase(d0, key: key)
        _ = sync.observe(d1, layout: d0, key: key, automatic: false)
        XCTAssertEqual(sync.observe(d1, layout: d0, key: key, automatic: false), .ask(d1))
        XCTAssertEqual(sync.observe(d0, layout: d0, key: key, automatic: false), .withdrawAsk)
        XCTAssertEqual(sync.observe(d0, layout: d0, key: key, automatic: false), .idle)
    }

    func testEmptySnapshotDowngradesToAsk() {
        let four = [s("a", 0, 0), s("b", 100, 0), s("c", 200, 0), s("d", 300, 0)]
        var sync = LayoutSync()
        sync.rebase(four, key: key)
        XCTAssertEqual(sync.observe([], layout: four, key: key, automatic: true), .waitToConfirm)
        XCTAssertEqual(sync.observe([], layout: four, key: key, automatic: true), .ask([]))
    }

    func testKeyChangeForgetsBaseline() {
        var sync = LayoutSync()
        sync.rebase(d0, key: key)
        let other = LayoutSync.Key(setup: "B", layout: "L")
        XCTAssertEqual(sync.observe(d2, layout: d0, key: other, automatic: true), .idle)
        XCTAssertFalse(sync.isArmed)
    }

    func testForgetDisarms() {
        var sync = LayoutSync()
        sync.rebase(d0, key: key)
        sync.forget()
        XCTAssertFalse(sync.isArmed)
        XCTAssertEqual(sync.observe(d1, layout: d0, key: key, automatic: true), .idle)
    }

    func testIsTrackingOnlyTheRebasedKey() {
        var sync = LayoutSync()
        XCTAssertFalse(sync.isTracking(key))
        sync.rebase(d0, key: key)
        XCTAssertTrue(sync.isTracking(key))
        XCTAssertFalse(sync.isTracking(LayoutSync.Key(setup: "B", layout: "L")))
        sync.forget()
        XCTAssertFalse(sync.isTracking(key))
    }

    func testChangeRevertedBeforeConfirmIsIdle() {
        var sync = LayoutSync()
        sync.rebase(d0, key: key)
        XCTAssertEqual(sync.observe(d1, layout: d0, key: key, automatic: false), .waitToConfirm)
        XCTAssertEqual(sync.observe(d0, layout: d0, key: key, automatic: false), .idle)
        XCTAssertEqual(sync.observe(d0, layout: d0, key: key, automatic: false), .idle)
    }

    func testFileDeletedBeforeArmingIsAChange() {
        var sync = LayoutSync()
        let layout = d0 + [s("gone", 500, 500)]
        XCTAssertEqual(sync.observe(d0, layout: layout, key: key, automatic: true), .waitToConfirm)
        XCTAssertEqual(sync.observe(d0, layout: layout, key: key, automatic: true), .update(d0))
    }

    func testOneDeletionIsUpdatedAutomatically() {
        let four = [s("a", 0, 0), s("b", 100, 0), s("c", 200, 0), s("d", 300, 0)]
        let three = Array(four.prefix(3))
        var sync = LayoutSync()
        sync.rebase(four, key: key)
        _ = sync.observe(three, layout: four, key: key, automatic: true)
        XCTAssertEqual(sync.observe(three, layout: four, key: key, automatic: true), .update(three))
    }

    func testMostIconsDeletedAsksEvenInAutomatic() {
        let four = [s("a", 0, 0), s("b", 100, 0), s("c", 200, 0), s("d", 300, 0)]
        let one = [s("a", 0, 0)]
        var sync = LayoutSync()
        sync.rebase(four, key: key)
        XCTAssertEqual(sync.observe(one, layout: four, key: key, automatic: true), .waitToConfirm)
        XCTAssertEqual(sync.observe(one, layout: four, key: key, automatic: true), .ask(one))
    }

    func testPendingQuestionIsTheDesktopAskedAbout() {
        var sync = LayoutSync()
        sync.rebase(d0, key: key)
        XCTAssertNil(sync.pendingQuestion(key))
        _ = sync.observe(d1, layout: d0, key: key, automatic: false)
        _ = sync.observe(d1, layout: d0, key: key, automatic: false)
        XCTAssertEqual(sync.pendingQuestion(key), d1)
        XCTAssertNil(sync.pendingQuestion(LayoutSync.Key(setup: "B", layout: "L")))
        sync.forget()
        XCTAssertNil(sync.pendingQuestion(key))
    }

    func testRebaseClearsAsk() {
        var sync = LayoutSync()
        sync.rebase(d0, key: key)
        _ = sync.observe(d1, layout: d0, key: key, automatic: false)
        XCTAssertEqual(sync.observe(d1, layout: d0, key: key, automatic: false), .ask(d1))
        sync.rebase(d1, key: key)
        XCTAssertEqual(sync.observe(d1, layout: d1, key: key, automatic: false), .idle)
    }

    // MARK: - After tracking stops

    private func asked(_ sync: inout LayoutSync, _ desktop: [IconSpot]) {
        sync.rebase(d0, key: key)
        _ = sync.observe(desktop, layout: d0, key: key, automatic: false)
        XCTAssertEqual(sync.observe(desktop, layout: d0, key: key, automatic: false), .ask(desktop))
    }

    func testModeChangeAppliesTheChangeOnScreen() {
        var sync = LayoutSync()
        asked(&sync, d1)
        sync.reconsider()
        XCTAssertTrue(sync.isArmed)
        XCTAssertEqual(sync.observe(d1, layout: d0, key: key, automatic: true), .waitToConfirm)
        XCTAssertEqual(sync.observe(d1, layout: d0, key: key, automatic: true), .update(d1))
    }

    func testTrackingResumesWhenNothingMovedMeanwhile() {
        // A wake or display event stopped tracking and took the question back.
        var sync = LayoutSync()
        asked(&sync, d1)
        sync.forget()
        sync.reconsider()
        XCTAssertEqual(sync.observe(d1, layout: d0, key: key, automatic: false), .waitToConfirm)
        XCTAssertTrue(sync.isArmed)
        XCTAssertEqual(sync.observe(d1, layout: d0, key: key, automatic: false), .ask(d1))
    }

    func testResumingKeepsAQuestionStillOnScreen() {
        var sync = LayoutSync()
        asked(&sync, d1)
        sync.forget()
        XCTAssertEqual(sync.observe(d1, layout: d0, key: key, automatic: false), .idle)
        XCTAssertTrue(sync.isArmed)
        XCTAssertEqual(sync.observe(d2, layout: d0, key: key, automatic: false), .waitToConfirm)
        XCTAssertEqual(sync.observe(d2, layout: d0, key: key, automatic: false), .ask(d2))
    }

    func testPileAfterTrackingStopsDoesNotResume() {
        var sync = LayoutSync()
        asked(&sync, d1)
        sync.forget()
        sync.reconsider()
        let pile = [s("a", 0, 0), s("b", 0, 0)]
        XCTAssertEqual(sync.observe(pile, layout: d0, key: key, automatic: true), .idle)
        XCTAssertFalse(sync.isArmed)
    }

    func testLastSeenDesktopBelongsToItsLayout() {
        var sync = LayoutSync()
        asked(&sync, d1)
        sync.forget()
        let other = LayoutSync.Key(setup: "A", layout: "M")
        XCTAssertEqual(sync.observe(d1, layout: d0, key: other, automatic: true), .idle)
        XCTAssertFalse(sync.isArmed)
    }

    func testResetForgetsTheLastSeenDesktop() {
        // A restore, undo or import rewrote the desktop or the layouts.
        var sync = LayoutSync()
        asked(&sync, d1)
        sync.reset()
        XCTAssertEqual(sync.observe(d1, layout: d0, key: key, automatic: true), .idle)
        XCTAssertFalse(sync.isArmed)
        XCTAssertNil(sync.memory)
    }

    func testMemoryIsTheLastDesktopSeenWhileTracking() {
        var sync = LayoutSync()
        sync.rebase(d0, key: key)
        _ = sync.observe(d1, layout: d0, key: key, automatic: false)
        XCTAssertEqual(sync.memory?.desktop, d1)
        XCTAssertEqual(sync.memory?.key, key)
        sync.forget()
        _ = sync.observe([s("a", 0, 0), s("b", 0, 0)], layout: d0, key: key, automatic: false)
        XCTAssertEqual(sync.memory?.desktop, d1)
    }

    func testRecalledDesktopResumesAfterRelaunch() {
        var sync = LayoutSync()
        sync.recall(d1, key: key)
        XCTAssertEqual(sync.observe(d1, layout: d0, key: key, automatic: false), .waitToConfirm)
        XCTAssertEqual(sync.observe(d1, layout: d0, key: key, automatic: false), .ask(d1))
    }
}
