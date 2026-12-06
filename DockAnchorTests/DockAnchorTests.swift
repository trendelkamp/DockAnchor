import CoreGraphics
import Foundation
import Testing
@testable import DockAnchor

struct DockAnchorTests {
    private let ultrawide = CGRect(x: 0, y: 0, width: 3840, height: 1600)
    private let below = CGRect(x: 939, y: 1600, width: 1920, height: 1080)
    private let right = CGRect(x: 3840, y: -223, width: 1440, height: 2560)

    @Test func avoidsMonitorBelowPreferredTarget() throws {
        let target = try #require(RelocationGeometry.target(
            frame: ultrawide, others: [below, right], edge: .bottom, preferred: 1920))
        #expect(target == CGPoint(x: 3349.5, y: 1599))
    }

    /// Regression test for #30: dragging a file to a non-anchor display's edge moved the Dock,
    /// because the event tap only listened for `.mouseMoved`.
    @Test func eventMaskIncludesDragEvents() {
        let mask = DockMonitor.pointerMotionEventMask
        for type in [CGEventType.mouseMoved, .leftMouseDragged, .rightMouseDragged, .otherMouseDragged] {
            #expect(mask & (CGEventMask(1) << CGEventMask(type.rawValue)) != 0, "missing \(type)")
        }
        // Clicks must not be intercepted.
        #expect(mask & (CGEventMask(1) << CGEventMask(CGEventType.leftMouseDown.rawValue)) == 0)
        #expect(mask & (CGEventMask(1) << CGEventMask(CGEventType.leftMouseUp.rawValue)) == 0)
    }

    /// Regression test for #2: tearing down an event tap must invalidate its port, not just
    /// disable it, or the window server keeps a disabled tap for every stop/restart.
    @Test func releaseMachPortInvalidatesPortAndRemovesSource() throws {
        let created = CFMachPortCreate(kCFAllocatorDefault, { _, _, _, _ in }, nil, nil)
        let port = try #require(created)
        let source = try #require(CFMachPortCreateRunLoopSource(kCFAllocatorDefault, port, 0))
        let runLoop = CFRunLoopGetCurrent()!
        CFRunLoopAddSource(runLoop, source, .commonModes)

        DockMonitor.releaseMachPort(port, source: source, from: runLoop)

        #expect(!CFMachPortIsValid(port))
        #expect(!CFRunLoopContainsSource(runLoop, source, .commonModes))
    }

    /// The watchdog maps the Dock window to a display by the window's center.
    @Test func dockWindowMapsToDisplayByCenter() {
        let displays: [(id: CGDirectDisplayID, frame: CGRect)] = [
            (1, CGRect(x: 0, y: 0, width: 3840, height: 2160)),        // main
            (2, CGRect(x: 3840, y: 0, width: 3840, height: 2160)),     // right
            (3, CGRect(x: 2148, y: -1440, width: 3440, height: 1440)), // above
        ]
        #expect(DockMonitor.displayID(containingCenterOf: displays[0].frame, displays: displays) == 1)
        #expect(DockMonitor.displayID(containingCenterOf: displays[1].frame, displays: displays) == 2)
        #expect(DockMonitor.displayID(containingCenterOf: displays[2].frame, displays: displays) == 3)
        // A window overlapping two displays belongs to the one holding its center.
        let straddling = CGRect(x: 3000, y: 0, width: 3840, height: 2160)
        #expect(DockMonitor.displayID(containingCenterOf: straddling, displays: displays) == 2)
        // Outside every display: unknown.
        let offscreen = CGRect(x: -5000, y: 0, width: 100, height: 100)
        #expect(DockMonitor.displayID(containingCenterOf: offscreen, displays: displays) == nil)
    }

    @Test func preservesExposedPreferredTarget() {
        #expect(RelocationGeometry.target(
            frame: ultrawide, others: [], edge: .bottom, preferred: 1920)
            == CGPoint(x: 1920, y: 1599))
    }

    @Test func rejectsFullyBlockedBottomEdge() {
        let covering = CGRect(x: 0, y: 1600, width: 3840, height: 100)
        #expect(RelocationGeometry.target(
            frame: ultrawide, others: [covering], edge: .bottom, preferred: 1920) == nil)
    }

    @Test func rejectsFullyBlockedRightEdge() {
        #expect(RelocationGeometry.target(
            frame: ultrawide, others: [right], edge: .right, preferred: 800) == nil)
    }

    @Test func usesExposedLeftEdge() {
        #expect(RelocationGeometry.target(
            frame: ultrawide, others: [below], edge: .left, preferred: 800)
            == CGPoint(x: 1, y: 800))
    }

    @Test func subtractsOverlappingNeighbors() throws {
        let overlapping = CGRect(x: 0, y: 1600, width: 1000, height: 100)
        let target = try #require(RelocationGeometry.target(
            frame: ultrawide, others: [below, overlapping], edge: .bottom, preferred: 1920))
        #expect(target == CGPoint(x: 3349.5, y: 1599))
    }

    @Test func avoidsCornerTargets() {
        #expect(RelocationGeometry.target(
            frame: ultrawide, others: [], edge: .bottom, preferred: 0)
            == CGPoint(x: 1920, y: 1599))
    }

    // MARK: - UpdateChecker.isVersionNewer (from bwya77/DockAnchor#32)

    @Test func patchBumpWithMatchingComponentCountIsDetected() {
        #expect(UpdateChecker.isVersionNewer("2.1.1", than: "2.1.0") == true)
    }

    @Test func patchBumpAgainstShorterCurrentVersionIsDetected() {
        #expect(UpdateChecker.isVersionNewer("2.1.5", than: "2.1") == true)
    }

    @Test func shorterLatestVersionIsNotTreatedAsOlder() {
        #expect(UpdateChecker.isVersionNewer("2.1", than: "2.1.5") == false)
    }

    @Test func majorVersionBumpIsDetectedRegardlessOfComponentCount() {
        #expect(UpdateChecker.isVersionNewer("2.0.0", than: "1.5") == true)
    }

    @Test func identicalVersionsAreNotNewer() {
        #expect(UpdateChecker.isVersionNewer("2.1.0", than: "2.1.0") == false)
    }

    @Test func olderVersionIsNotNewer() {
        #expect(UpdateChecker.isVersionNewer("2.0.9", than: "2.1.0") == false)
    }

    @Test func doubleDigitMinorVersionComparesNumericallyNotLexically() {
        #expect(UpdateChecker.isVersionNewer("1.10", than: "1.9") == true)
    }

    @Test func malformedVersionStringsAreNotTreatedAsNewer() {
        #expect(UpdateChecker.isVersionNewer("not-a-version", than: "2.1.0") == false)
        #expect(UpdateChecker.isVersionNewer("2.1.0", than: "not-a-version") == false)
    }

    // MARK: - Migration from the original bundle identifier

    @Test func legacySettingsAreCopiedWithoutOverwritingOrSystemKeys() throws {
        let suite = "DockAnchorTests.migration.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(false, forKey: "hideFromDock")

        let legacy: [String: Any] = [
            "selectedDisplayUUID": "9588FAFC-SN78327",
            "hideFromDock": true,
            "cursorOffset": 80.0,
            "NSWindow Frame main": "0 0 420 680",
            "com.apple.something": 1,
        ]
        let copied = AppSettings.migrateLegacySettings(from: legacy, into: defaults)

        #expect(copied == ["cursorOffset", "selectedDisplayUUID"])
        #expect(defaults.string(forKey: "selectedDisplayUUID") == "9588FAFC-SN78327")
        #expect(defaults.double(forKey: "cursorOffset") == 80.0)
        #expect(defaults.bool(forKey: "hideFromDock") == false)
        #expect(defaults.object(forKey: "NSWindow Frame main") == nil)
        #expect(defaults.object(forKey: "com.apple.something") == nil)
    }

    // MARK: - Corners (a bottom-right hot corner moved the Dock to another display)

    @Test func triggerZoneIncludesCorners() {
        let right = CGRect(x: 3840, y: 0, width: 3840, height: 2160)
        let bottom = DockMonitor.dockTriggerZone(for: right, dockPosition: .bottom)
        #expect(bottom.contains(CGPoint(x: 7679, y: 2159)))
        #expect(bottom.contains(CGPoint(x: 3840, y: 2159)))
        #expect(bottom.contains(CGPoint(x: 5000, y: 2150)))
        #expect(!bottom.contains(CGPoint(x: 5000, y: 2149)))
        #expect(!bottom.contains(CGPoint(x: 7680, y: 2159)))
        let left = DockMonitor.dockTriggerZone(for: right, dockPosition: .left)
        #expect(left.contains(CGPoint(x: 3840, y: 0)) && left.contains(CGPoint(x: 3840, y: 2159)))
        let rightEdge = DockMonitor.dockTriggerZone(for: right, dockPosition: .right)
        #expect(rightEdge.contains(CGPoint(x: 7679, y: 0)) && rightEdge.contains(CGPoint(x: 7679, y: 2159)))
    }

    // MARK: - Diagnostic log

    @Test func displayChangeFlagsAreNamed() {
        #expect(DockMonitor.describe(flags: [.addFlag]) == "add")
        #expect(DockMonitor.describe(flags: [.enabledFlag, .desktopShapeChangedFlag]) == "enabled+desktopShapeChanged")
        #expect(DockMonitor.describe(flags: []) == "none (0)")
    }

    @Test func displaysAreDescribedWithoutSerialNumbers() {
        let text = DockMonitor.describe(name: "LG ULTRAWIDE", id: 3, frame: CGRect(x: 3840, y: 0, width: 3440, height: 1440))
        #expect(text == "LG ULTRAWIDE (id 3, 3840,0 3440x1440)")
    }
}
