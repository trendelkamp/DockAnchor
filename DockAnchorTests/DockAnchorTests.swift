//
//  DockAnchorTests.swift
//  DockAnchorTests
//
//  Created by Bradley Wyatt on 7/2/25.
//

import Testing
import CoreGraphics
@testable import DockAnchor

struct DockAnchorTests {

    @Test func example() async throws {
        // Write your test here and use APIs like `#expect(...)` to check expected conditions.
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

}
