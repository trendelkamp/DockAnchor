#!/usr/bin/env python3
"""Exercise production event filtering with harmless, unposted CGEvents.

No Accessibility permission, Xcode, or changes to the live Dock are needed.
The small harness omits DockMonitor's GUI/permission-dependent initialization.
"""
from pathlib import Path
import os
import subprocess
import tempfile

root = Path(__file__).resolve().parents[1]
source = (root / "DockAnchor/DockMonitor.swift").read_text()

def function(name):
    start = source.index("func " + name + "(")
    brace = source.index("{", start)
    depth = 1
    end = brace + 1
    while depth:
        depth += (source[end] == "{") - (source[end] == "}")
        end += 1
    return source[start:end] + "\n"

start = source.index("func startMonitoring()")
mask_start = source.index("let mouseMovedMask", start)
mask_end = source.index("eventTap = CGEvent.tapCreate", mask_start)
mask = source[mask_start:mask_end]

harness = '''
import Foundation
import CoreGraphics

final class EventHarness {
    var isRelocating = false
    let syntheticEventMarker: Int64 = 0xD0C4A5C4
    var blockedLocation = true
    var isMonitoring = true
    var statusMessage = ""
    var scheduled = 0
    var anchorDisplayID: UInt32 = 1
    func scheduleRelocation(after delay: TimeInterval, requiresWakeOptIn: Bool = false) { scheduled += 1 }
    func getCurrentDockDisplayID() -> UInt32? { nil }
    func updateAvailableDisplays() {}
    func relocateDockToAnchoredDisplay() {}
    func shouldBlockDockMovement(at point: CGPoint) -> Bool { blockedLocation }
    func mask() -> CGEventMask {
''' + mask + '''
        return eventMask
    }
''' + function("handleMouseEvent") + function("handleScreenUnlock") + function("handleSystemWake") + '''
}

final class AppSettings {
    static let shared = AppSettings()
    var autoRelocateDock = true
    var relocateAfterWake = false
}

var failures = 0
var checks = 0
func check(_ condition: Bool, _ name: String) {
    checks += 1
    if condition { print("PASS: " + name) }
    else { failures += 1; print("FAIL: " + name) }
}
let monitor = EventHarness()
let proxy = OpaquePointer(bitPattern: 1)!
let source = CGEventSource(stateID: .privateState)
for type in [CGEventType.mouseMoved, .leftMouseDragged, .rightMouseDragged, .otherMouseDragged] {
    let event = CGEvent(mouseEventSource: source, mouseType: type,
                        mouseCursorPosition: CGPoint(x: 2000, y: 1079), mouseButton: .left)!
    check(monitor.mask() & (1 << type.rawValue) != 0, "tap observes \\(type)")
    check(monitor.handleMouseEvent(proxy: proxy, type: type, event: event) == nil,
          "blocks non-anchor edge for \\(type)")
    monitor.blockedLocation = false
    check(monitor.handleMouseEvent(proxy: proxy, type: type, event: event) != nil,
          "preserves ordinary movement for \\(type)")
    monitor.blockedLocation = true
}
let restored = CGEvent(mouseEventSource: source, mouseType: .mouseMoved,
                       mouseCursorPosition: CGPoint(x: 2000, y: 1079), mouseButton: .left)!
restored.setIntegerValueField(.eventSourceUserData, value: monitor.syntheticEventMarker)
check(monitor.handleMouseEvent(proxy: proxy, type: .mouseMoved, event: restored) != nil,
      "late synthetic cursor restore passes after relocation ends")
monitor.isRelocating = true
check(monitor.handleMouseEvent(proxy: proxy, type: .mouseMoved, event: restored) != nil,
      "synthetic cursor restore passes during relocation")
let hardware = CGEvent(mouseEventSource: CGEventSource(stateID: .privateState), mouseType: .mouseMoved,
                       mouseCursorPosition: .zero, mouseButton: .left)!
check(monitor.handleMouseEvent(proxy: proxy, type: .mouseMoved, event: hardware) == nil,
      "hardware motion suppressed during relocation")
let up = CGEvent(mouseEventSource: source, mouseType: .leftMouseUp,
                 mouseCursorPosition: .zero, mouseButton: .left)!
check(monitor.handleMouseEvent(proxy: proxy, type: .leftMouseUp, event: up) != nil,
      "mouse button releases always pass")
for wake in [false, true] {
    monitor.scheduled = 0
    AppSettings.shared.autoRelocateDock = false
    AppSettings.shared.relocateAfterWake = true
    if wake { monitor.handleSystemWake() } else { monitor.handleScreenUnlock() }
    check(monitor.scheduled == 0, "Auto-Move off prevents automatic movement (wake=\\(wake))")
    AppSettings.shared.autoRelocateDock = true
    AppSettings.shared.relocateAfterWake = false
    monitor.scheduled = 0
    if wake { monitor.handleSystemWake() } else { monitor.handleScreenUnlock() }
    check(monitor.scheduled == 0, "wake/unlock movement requires opt-in (wake=\\(wake))")
    AppSettings.shared.relocateAfterWake = true
    monitor.scheduled = 0
    if wake { monitor.handleSystemWake() } else { monitor.handleScreenUnlock() }
    check(monitor.scheduled == 1, "opt-in schedules one move (wake=\\(wake))")
}
print("\\(checks - failures)/\\(checks) event and wake checks passed")
exit(failures == 0 ? 0 : 1)
'''

cache = root / ".build/module-cache"
cache.mkdir(parents=True, exist_ok=True)
with tempfile.TemporaryDirectory(prefix="dockanchor-tests-") as directory:
    directory = Path(directory)
    swift = directory / "main.swift"
    swift.write_text(harness)
    executable = directory / "tests"
    subprocess.run(["xcrun", "swiftc", "-module-cache-path", str(cache), str(swift), "-o", str(executable)], check=True)
    subprocess.run([str(executable)], check=True)

    geometry = directory / "geometry-tests"
    subprocess.run(["xcrun", "swiftc", "-module-cache-path", str(cache),
                    str(root / "DockAnchor/RelocationGeometry.swift"),
                    str(root / "scripts/test-geometry.swift"), "-o", str(geometry)], check=True)
    subprocess.run([str(geometry)], check=True)
