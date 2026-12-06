//
//  DockMonitor.swift
//  DockAnchor
//
//  Created by Bradley Wyatt on 7/2/25.
//

import Foundation
import Cocoa
import ApplicationServices
import Carbon
import CoreGraphics
import Combine
import IOKit
import SwiftUI
import os

// MARK: - EDID Serial Number Extraction

/// Extracts the physical serial number from a display's EDID data
/// This provides rock-solid identification even when swapping ports or with identical monitors
private func getDisplaySerialNumber(for displayID: CGDirectDisplayID) -> UInt32? {
    // Get the vendor and product info from IOKit
    var iterator: io_iterator_t = 0
    let matching = IOServiceMatching("IODisplayConnect")

    guard IOServiceGetMatchingServices(kIOMainPortDefault, matching, &iterator) == KERN_SUCCESS else {
        return nil
    }
    defer { IOObjectRelease(iterator) }

    while case let service = IOIteratorNext(iterator), service != 0 {
        defer { IOObjectRelease(service) }

        // Get the display info dictionary
        if let info = IODisplayCreateInfoDictionary(service, IOOptionBits(kIODisplayOnlyPreferredName))?.takeRetainedValue() as? [String: Any] {
            // Check if this is the right display by matching vendor/product
            if let vendorID = info[kDisplayVendorID] as? Int,
               let productID = info[kDisplayProductID] as? Int,
               let serialNumber = info[kDisplaySerialNumber] as? Int {

                // Verify this matches our display
                let displayVendor = CGDisplayVendorNumber(displayID)
                let displayProduct = CGDisplayModelNumber(displayID)
                let displaySerial = CGDisplaySerialNumber(displayID)

                if UInt32(vendorID) == displayVendor && UInt32(productID) == displayProduct {
                    // Return EDID serial if available, otherwise display serial
                    if serialNumber != 0 {
                        return UInt32(serialNumber)
                    } else if displaySerial != 0 {
                        return displaySerial
                    }
                }
            }
        }
    }

    // Fallback: Try CGDisplaySerialNumber directly
    let serial = CGDisplaySerialNumber(displayID)
    return serial != 0 ? serial : nil
}

/// Creates a stable display fingerprint combining UUID and serial number
private func createStableDisplayFingerprint(for displayID: CGDirectDisplayID) -> String {
    // Get UUID
    var uuidString = "DisplayID-\(displayID)"
    if let uuid = CGDisplayCreateUUIDFromDisplayID(displayID) {
        let uuidRef = uuid.takeRetainedValue()
        uuidString = CFUUIDCreateString(nil, uuidRef) as String
    }

    // Get serial number for additional stability
    if let serialNumber = getDisplaySerialNumber(for: displayID), serialNumber != 0 {
        return "\(uuidString)-SN\(serialNumber)"
    }

    // Get vendor/model as additional fallback identifiers
    let vendor = CGDisplayVendorNumber(displayID)
    let model = CGDisplayModelNumber(displayID)
    if vendor != 0 || model != 0 {
        return "\(uuidString)-V\(vendor)M\(model)"
    }

    return uuidString
}

class DockMonitor: NSObject, ObservableObject {
    static let shared = DockMonitor()

    /// Diagnostic log, kept in the system log only. Read it with:
    /// `log show --last 1h --predicate 'subsystem == "net.trendelkamp.DockAnchor"'`
    /// It names displays by name, ID and frame, never by serial number.
    static let log = Logger(subsystem: "net.trendelkamp.DockAnchor", category: "monitor")
    /// Display the pointer was last blocked on, so a blocked edge is logged once per visit.
    private var lastBlockedDisplayID: CGDirectDisplayID?
    /// Display list as last logged.
    private var lastLoggedDisplays = ""

    @Published var isActive = false
    @Published var anchoredDisplay: String = "Primary"
    @Published var statusMessage = "Dock Anchor Ready"
    @Published var availableDisplays: [DisplayInfo] = []
    @Published var needsPermissionReset = false

    private var eventTap: CFMachPort?
    private var runLoopSource: CFRunLoopSource?
    private var isMonitoring = false
    private var anchorDisplayUUID: String = "" {  // Hardware UUID for stable anchor tracking
        didSet {
            guard anchorDisplayUUID != oldValue, !oldValue.isEmpty else { return }
            Self.log.notice("Anchor display changed: \(self.describeDisplay(uuid: oldValue), privacy: .public) -> \(self.describeDisplay(uuid: self.anchorDisplayUUID), privacy: .public)")
        }
    }
    private var dockPosition: DockPosition = .bottom
    private var cancellables = Set<AnyCancellable>()
    private var permissionCheckTimer: Timer?
    private var pendingRelocationWork: DispatchWorkItem?
    /// Set when monitoring was stopped for sleep, so it is restarted after wake.
    private var resumeMonitoringAfterWake = false

    // MARK: - Dock Watchdog
    /// Periodically checks that the Dock is still on the anchor display and moves it back
    /// if it slipped away (e.g. through an edge the event tap could not block).
    private var dockWatchdogTimer: Timer?
    /// Watchdog check interval.
    private let dockWatchdogInterval: TimeInterval = 1.0
    /// Consecutive checks that found the Dock off the anchor display.
    private var dockOffAnchorChecks = 0
    /// Watchdog relocations since the Dock was last seen on the anchor display.
    private var watchdogRelocationAttempts = 0
    /// Stop retrying after this many relocations that did not bring the Dock back,
    /// so the cursor isn't warped over and over when relocation can't succeed.
    /// Each relocation already retries up to 3 times on its own.
    private let maxWatchdogRelocationAttempts = 2

    /// Gets the current anchor display ID (derived from UUID)
    private var anchorDisplayID: CGDirectDisplayID {
        return availableDisplays.first { $0.uuid == anchorDisplayUUID }?.id ?? CGMainDisplayID()
    }

    /// Flag to suppress user mouse input during dock relocation
    private var relocationInFlight = false
    private var relocationRequestedWhileInFlight = false
    private var isRelocating = false

    /// Magic value to identify our synthetic events (so we don't block our own events)
    private let syntheticEventMarker: Int64 = 0xD0C4A5C4 // "DOCKASCR" in hex-ish

    /// Pointer-motion events that can carry the cursor into a Dock trigger zone.
    /// While a mouse button is held (dragging a file, window or tab), macOS sends
    /// the *MouseDragged types instead of `.mouseMoved`, so all of them must be watched.
    static let pointerMotionEventTypes: [CGEventType] = [
        .mouseMoved,
        .leftMouseDragged,
        .rightMouseDragged,
        .otherMouseDragged,
    ]

    /// Event tap mask covering every pointer-motion event type.
    static let pointerMotionEventMask: CGEventMask = pointerMotionEventTypes.reduce(0) {
        $0 | (CGEventMask(1) << CGEventMask($1.rawValue))
    }

    enum DockPosition {
        case bottom, left, right
    }
    
    struct DisplayInfo: Identifiable, Hashable {
        let id: CGDirectDisplayID
        let uuid: String  // Stable fingerprint combining UUID + serial number
        let serialNumber: UInt32?  // Physical serial number from EDID
        let frame: CGRect
        let name: String
        let isPrimary: Bool

        func hash(into hasher: inout Hasher) {
            hasher.combine(uuid)
            hasher.combine(frame.origin.x)
            hasher.combine(frame.origin.y)
            hasher.combine(frame.size.width)
            hasher.combine(frame.size.height)
        }

        static func == (lhs: DisplayInfo, rhs: DisplayInfo) -> Bool {
            return lhs.uuid == rhs.uuid &&
                   lhs.frame.origin.x == rhs.frame.origin.x &&
                   lhs.frame.origin.y == rhs.frame.origin.y &&
                   lhs.frame.size.width == rhs.frame.size.width &&
                   lhs.frame.size.height == rhs.frame.size.height
        }
    }

    /// Creates a stable display identifier combining UUID and physical serial number
    /// This ensures rock-solid identification even when swapping ports or with identical monitors
    private static func getDisplayUUID(for displayID: CGDirectDisplayID) -> String {
        return createStableDisplayFingerprint(for: displayID)
    }

    /// Gets just the serial number for a display (for display in UI if needed)
    private static func getSerialNumber(for displayID: CGDirectDisplayID) -> UInt32? {
        return getDisplaySerialNumber(for: displayID)
    }

    /// Gets the display ID for a given UUID (public interface for AppSettings)
    /// Uses flexible matching to handle migration from old UUID-only format to new UUID+Serial format
    func getDisplayID(forUUID uuid: String) -> CGDirectDisplayID? {
        // First try exact match
        if let exactMatch = availableDisplays.first(where: { $0.uuid == uuid }) {
            return exactMatch.id
        }
        // Try flexible matching - extract base UUID
        let baseUUID = extractBaseUUID(from: uuid)
        return availableDisplays.first { extractBaseUUID(from: $0.uuid) == baseUUID }?.id
    }

    /// Gets the UUID for a given display ID (public interface for AppSettings)
    func getDisplayUUID(forID displayID: CGDirectDisplayID) -> String? {
        return availableDisplays.first { $0.id == displayID }?.uuid
    }

    /// Checks if a display with the given UUID is available (flexible matching)
    func isDisplayAvailable(uuid: String) -> Bool {
        // First try exact match
        if availableDisplays.contains(where: { $0.uuid == uuid }) {
            return true
        }
        // Try flexible matching
        let baseUUID = extractBaseUUID(from: uuid)
        return availableDisplays.contains { extractBaseUUID(from: $0.uuid) == baseUUID }
    }

    /// Gets the current UUID for a display that matches the given UUID (may have different suffix)
    func getCurrentUUID(matching uuid: String) -> String? {
        // First try exact match
        if let exactMatch = availableDisplays.first(where: { $0.uuid == uuid }) {
            return exactMatch.uuid
        }
        // Try flexible matching
        let baseUUID = extractBaseUUID(from: uuid)
        return availableDisplays.first { extractBaseUUID(from: $0.uuid) == baseUUID }?.uuid
    }

    /// Extracts the base UUID portion from a fingerprint (removes -SN or -V suffixes)
    private func extractBaseUUID(from fingerprint: String) -> String {
        if let snRange = fingerprint.range(of: "-SN") {
            return String(fingerprint[..<snRange.lowerBound])
        }
        if let vRange = fingerprint.range(of: "-V") {
            return String(fingerprint[..<vRange.lowerBound])
        }
        return fingerprint
    }
    
    override init() {
        super.init()
        setupInitialState()
        setupNotificationObservers()
    }
    
    private func setupInitialState() {
        // Initialize with main display UUID
        anchorDisplayUUID = Self.getDisplayUUID(for: CGMainDisplayID())
        updateAvailableDisplays()
        detectCurrentDockPosition()
        setupDisplayConfigurationMonitoring()
        _ = requestAccessibilityPermissions()
    }
    
    private func setupNotificationObservers() {
        NotificationCenter.default.publisher(for: .anchorDisplayChanged)
            .compactMap { $0.object as? String }
            .receive(on: DispatchQueue.main)
            .sink { [weak self] newDisplayUUID in
                self?.changeAnchorDisplay(toUUID: newDisplayUUID)
            }
            .store(in: &cancellables)

        NotificationCenter.default.publisher(for: .defaultAnchorDisplayChanged)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                // When default anchor setting changes and no profile is active,
                // update to the new default if the current display is unavailable
                guard let self = self else { return }
                if AppSettings.shared.activeProfileID == nil {
                    self.applyDefaultAnchorIfNeeded()
                }
            }
            .store(in: &cancellables)

        // Stop the event tap before sleep and recreate it after wake. A tap that lives
        // across sleep can come back invalid, which left the Dock unprotected.
        NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.willSleepNotification)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                guard let self, self.isMonitoring else { return }
                Self.log.notice("System will sleep: stopping protection until wake")
                self.resumeMonitoringAfterWake = true
                self.stopMonitoring()
            }
            .store(in: &cancellables)

        NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.didWakeNotification)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                guard let self, self.resumeMonitoringAfterWake else { return }
                // Give the display and input systems a moment to come back.
                DispatchQueue.main.asyncAfter(deadline: .now() + 2.0) { [weak self] in
                    guard let self, self.resumeMonitoringAfterWake else { return }
                    self.resumeMonitoringAfterWake = false
                    Self.log.notice("System woke: restarting protection")
                    self.startMonitoring()
                }
            }
            .store(in: &cancellables)

        // Listen for system wake from sleep — catches wakes where the screen doesn't lock
        // (e.g., "Require password after sleep: Never/5 minutes").
        NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.didWakeNotification)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                self?.handleSystemWake()
            }
            .store(in: &cancellables)

        // Listen for screen unlock — the most reliable trigger for the clamshell case.
        // By the time the user authenticates, all displays are online and the Dock has
        // already settled, so a much shorter stabilization delay is needed.
        // This is a distributed notification posted by the macOS screensaver/lock mechanism.
        DistributedNotificationCenter.default().publisher(for: Notification.Name("com.apple.screenIsUnlocked"))
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                self?.handleScreenUnlock()
            }
            .store(in: &cancellables)
    }

    /// Schedules a dock relocation, cancelling any already-pending one.
    /// All auto-relocation triggers (wake, unlock, display connect) funnel through
    /// here so only ever one relocation sweep is queued at a time.
    private func scheduleRelocation(after delay: TimeInterval, requiresWakeOptIn: Bool = false) {
        pendingRelocationWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self = self else { return }
            self.pendingRelocationWork = nil
            guard AppSettings.shared.autoRelocateDock,
                  !requiresWakeOptIn || AppSettings.shared.relocateAfterWake else { return }
            self.relocateDockToAnchoredDisplay()
        }
        pendingRelocationWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }

    /// Re-anchors the dock after the system wakes from sleep.
    /// macOS resets the Dock to the primary display on wake; this corrects it.
    private func handleSystemWake() {
        // Passive protection never requires moving the pointer after wake.
        guard AppSettings.shared.autoRelocateDock, AppSettings.shared.relocateAfterWake else { return }

        statusMessage = "System woke from sleep — re-anchoring dock..."

        // Do NOT call updateAvailableDisplays() here immediately. On wake, displays come
        // back online one at a time. Calling it while only the primary display has registered
        // would trigger validateCurrentAnchorDisplay() with a single-display list and could
        // temporarily redirect the anchor away from the user's saved preference.

        // Route through the shared scheduler so any later trigger (unlock, addFlag, etc.)
        // cancels this and replaces it with its own — preventing a double sweep.
        scheduleRelocation(after: 3.0, requiresWakeOptIn: true)

        // Retry at 8 s in case the first attempt fired before the Dock was ready.
        // relocateDockToAnchoredDisplay() is a no-op when the dock is already correct,
        // so this is always safe to call.
        DispatchQueue.main.asyncAfter(deadline: .now() + 8.0) { [weak self] in
            guard let self = self, AppSettings.shared.autoRelocateDock,
                  AppSettings.shared.relocateAfterWake else { return }
            if let currentDock = self.getCurrentDockDisplayID(), currentDock != self.anchorDisplayID {
                self.relocateDockToAnchoredDisplay()
            }
        }
    }

    /// Re-anchors the dock after the user unlocks the screen.
    /// By unlock time all displays and the Dock are fully initialized, so only
    /// a short stabilization delay is needed before relocating.
    private func handleScreenUnlock() {
        Self.log.notice("Screen unlocked")
        guard AppSettings.shared.autoRelocateDock, AppSettings.shared.relocateAfterWake else { return }

        statusMessage = "Screen unlocked — re-anchoring dock..."

        // 1 s is enough: the display system is fully up by the time the user has
        // authenticated. Routing through scheduleRelocation() cancels any pending
        // wake or addFlag relocation so only one sweep fires.
        scheduleRelocation(after: 1.0, requiresWakeOptIn: true)
    }

    /// Gets the UUID of the built-in display (if available)
    func getBuiltInDisplayUUID() -> String? {
        return availableDisplays.first { $0.name.contains("Built-in") }?.uuid
    }

    /// Gets the UUID of the main (primary) display
    func getMainDisplayUUID() -> String {
        return Self.getDisplayUUID(for: CGMainDisplayID())
    }

    /// Gets the appropriate default anchor display UUID based on user settings
    func getDefaultAnchorDisplayUUID() -> String {
        switch AppSettings.shared.defaultAnchorDisplay {
        case .builtIn:
            // Try to use built-in display, fall back to main if not available
            return getBuiltInDisplayUUID() ?? getMainDisplayUUID()
        case .main:
            return getMainDisplayUUID()
        }
    }

    /// Applies the default anchor display setting if no specific display is selected
    private func applyDefaultAnchorIfNeeded() {
        let defaultUUID = getDefaultAnchorDisplayUUID()
        if anchorDisplayUUID != defaultUUID {
            anchorDisplayUUID = defaultUUID
            updateAnchoredDisplayName()
            AppSettings.shared.selectedDisplayUUID = defaultUUID
        }
    }
    
    func updateAvailableDisplays() {
        let newDisplays = getAllDisplays()

        // Update the displays array
        availableDisplays = newDisplays

        let listed = newDisplays.map { Self.describe(name: $0.name, id: $0.id, frame: $0.frame) + ($0.isPrimary ? " main" : "") }
            .joined(separator: "; ")
        if listed != lastLoggedDisplays {
            lastLoggedDisplays = listed
            Self.log.notice("Displays: \(listed.isEmpty ? "none" : listed, privacy: .public)")
        }

        // Re-detect dock position in case the user changed dock orientation
        detectCurrentDockPosition()
        validateCurrentAnchorDisplay()
        updateAnchoredDisplayName()

        // Notify on main queue to ensure UI updates
        DispatchQueue.main.async {
            self.objectWillChange.send()
            NotificationCenter.default.post(name: .displaysDidChange, object: nil)
        }
    }
    
    private func validateCurrentAnchorDisplay() {
        // The saved anchor (chosen by the user or set by a profile) wins whenever its display is
        // in the list. The branches below only pick a stand-in while it is missing. Before, only
        // the .addFlag handler switched back to the saved anchor, so a stand-in picked from a
        // partial list (displays can wake one at a time) could stay after the saved display was
        // back, and the next relocation moved the Dock to the stand-in.
        if let savedUUID = getCurrentUUID(matching: AppSettings.shared.selectedDisplayUUID) {
            anchorDisplayUUID = savedUUID
            return
        }

        // If there's only one display, use it temporarily — but DON'T persist to AppSettings.
        // On wake from sleep, displays come back online one at a time; overwriting
        // selectedDisplayUUID here would permanently corrupt the user's saved preference
        // before the second display has had a chance to register.
        if availableDisplays.count == 1, let onlyDisplay = availableDisplays.first {
            if anchorDisplayUUID != onlyDisplay.uuid {
                Self.log.notice("Saved anchor display is not connected: using the only display as stand-in")
                anchorDisplayUUID = onlyDisplay.uuid
                // Intentionally NOT updating AppSettings.selectedDisplayUUID here —
                // same approach as the "anchor unavailable" path below.
            }
            return
        }

        // Check if the current anchor display is still available (using flexible matching)
        let isAnchorDisplayAvailable = isDisplayAvailable(uuid: anchorDisplayUUID)

        if !isAnchorDisplayAvailable {
            // Anchor display is no longer available, temporarily switch to default anchor display
            // but DON'T update AppSettings - we preserve user's preference for reconnection
            let defaultUUID = getDefaultAnchorDisplayUUID()
            Self.log.notice("Anchor display is not connected: using the default display as stand-in")
            anchorDisplayUUID = defaultUUID
            let defaultName = AppSettings.shared.defaultAnchorDisplay == .builtIn ? "Built-in" : "Primary"
            statusMessage = "Anchor display unavailable - temporarily using \(defaultName)"

            // Reset status message after 3 seconds
            DispatchQueue.main.asyncAfter(deadline: .now() + 3.0) { [weak self] in
                guard let self = self else { return }
                if self.isActive {
                    self.statusMessage = "Dock Anchor Active - Monitoring mouse movement"
                } else {
                    self.statusMessage = "Dock Anchor Ready"
                }
            }
        } else if let currentUUID = getCurrentUUID(matching: anchorDisplayUUID),
                  currentUUID != anchorDisplayUUID {
            // Display is available but fingerprint may have been updated (e.g., serial number now available)
            anchorDisplayUUID = currentUUID
        }
    }

    private func updateAnchoredDisplayName() {
        if let display = availableDisplays.first(where: { $0.uuid == anchorDisplayUUID }) {
            anchoredDisplay = display.name
        }
    }

    /// Change anchor display by UUID (preferred method for stable identification)
    func changeAnchorDisplay(toUUID uuid: String) {
        // Validate that the requested display is available
        let isDisplayAvailable = availableDisplays.contains { $0.uuid == uuid }

        if isDisplayAvailable {
            anchorDisplayUUID = uuid
            updateAnchoredDisplayName()
            statusMessage = "Anchor changed to \(anchoredDisplay)"
        } else {
            // Requested display is not available, use default anchor display instead
            let defaultUUID = getDefaultAnchorDisplayUUID()
            anchorDisplayUUID = defaultUUID
            updateAnchoredDisplayName()
            let defaultName = AppSettings.shared.defaultAnchorDisplay == .builtIn ? "Built-in" : "Primary"
            statusMessage = "Requested display not available - using \(defaultName)"

            // Update the settings to reflect the actual change
            NotificationCenter.default.post(name: .anchorDisplayChanged, object: defaultUUID)
        }
        
        // Reset status message after 3 seconds
        DispatchQueue.main.asyncAfter(deadline: .now() + 3.0) { [weak self] in
            guard let self = self else { return }
            if self.isActive {
                self.statusMessage = "Dock Anchor Active - Monitoring mouse movement"
            } else {
                self.statusMessage = "Dock Anchor Ready"
            }
        }
    }

    /// Change anchor display by display ID (convenience method - converts to UUID internally)
    func changeAnchorDisplay(to displayID: CGDirectDisplayID) {
        let uuid = Self.getDisplayUUID(for: displayID)
        changeAnchorDisplay(toUUID: uuid)
    }

    private func detectCurrentDockPosition() {
        // Dock position detection - kept for internal logic if needed
        // The app primarily handles bottom dock position as left/right have predictable behavior
        dockPosition = .bottom
    }
    
    func requestAccessibilityPermissions() -> Bool {
        // Check if already trusted (without prompting)
        let trusted = AXIsProcessTrusted()

        if !trusted {
            DispatchQueue.main.async { [weak self] in
                self?.statusMessage = "Accessibility permissions required"
            }
        } else {
            DispatchQueue.main.async { [weak self] in
                self?.needsPermissionReset = false
            }
        }

        return trusted
    }

    /// Prompts for accessibility permissions by opening System Preferences
    /// Note: On modern macOS, the system dialog often just opens System Preferences
    /// without actually adding the app - users must manually add it with the + button
    func promptForAccessibilityPermissions() {
        // Use the string key directly to avoid takeRetainedValue() issues
        let options = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
        AXIsProcessTrustedWithOptions(options)
    }

    /// Checks accessibility permissions without prompting
    private func checkAccessibilityPermissions() -> Bool {
        return AXIsProcessTrusted()
    }

    /// Opens System Preferences to the Accessibility pane
    func openAccessibilityPreferences() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") {
            NSWorkspace.shared.open(url)
        }
    }

    /// Starts the timer that periodically checks if permissions are still valid
    private func startPermissionMonitoring() {
        // Check every 2 seconds for permission changes
        permissionCheckTimer = Timer.scheduledTimer(withTimeInterval: 2.0, repeats: true) { [weak self] _ in
            self?.verifyPermissionsAndTapValidity()
        }
    }

    /// Stops the permission monitoring timer
    private func stopPermissionMonitoring() {
        permissionCheckTimer?.invalidate()
        permissionCheckTimer = nil
    }

    /// Verifies that accessibility permissions are still granted and event tap is valid
    private func verifyPermissionsAndTapValidity() {
        guard isMonitoring else { return }

        // Check if accessibility permissions are still granted
        if !checkAccessibilityPermissions() {
            Self.log.error("Accessibility permission was revoked: stopping protection")
            DispatchQueue.main.async { [weak self] in
                self?.statusMessage = "Accessibility permissions revoked - stopping monitoring"
                self?.stopMonitoring()
            }
            return
        }

        // A tap can become invalid (e.g. across sleep) or stay disabled. Recreate it
        // instead of stopping, so protection doesn't silently end until the next launch.
        if let tap = eventTap {
            if !CFMachPortIsValid(tap) {
                DispatchQueue.main.async { [weak self] in
                    self?.restartMonitoring(reason: "Event tap invalidated")
                }
            } else if !CGEvent.tapIsEnabled(tap: tap) && !isRelocating {
                Self.log.notice("Event tap was disabled: enabled it again")
                CGEvent.tapEnable(tap: tap, enable: true)
            }
        }
    }

    /// Tears down and recreates the event tap while keeping protection on.
    private func restartMonitoring(reason: String) {
        guard isMonitoring else { return }
        Self.log.notice("Restarting protection: \(reason, privacy: .public)")
        stopMonitoring()
        startMonitoring()
        statusMessage = "\(reason) - protection restarted"
    }

    func startMonitoring() {
        guard requestAccessibilityPermissions() else {
            Self.log.error("Cannot start protection: Accessibility permission is missing")
            statusMessage = "Please grant accessibility permissions in System Preferences"
            return
        }
        
        guard !isMonitoring else { return }
        
        updateAvailableDisplays()
        
        // Watch plain moves and drags. Tap-disabled notifications (handled in the callback)
        // are delivered to every tap regardless of its mask, so they need no bits here.
        let eventMask = Self.pointerMotionEventMask

        eventTap = CGEvent.tapCreate(
            tap: .cgSessionEventTap,
            place: .headInsertEventTap,
            options: .defaultTap,
            eventsOfInterest: eventMask,
            callback: { (proxy, type, event, refcon) -> Unmanaged<CGEvent>? in
                let monitor = Unmanaged<DockMonitor>.fromOpaque(refcon!).takeUnretainedValue()
                // Recover if the system disabled tap due to timeout or user input
                if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
                    if let tap = monitor.eventTap {
                        CGEvent.tapEnable(tap: tap, enable: true)
                        DockMonitor.log.notice("Event tap was disabled by the system (\(type == .tapDisabledByTimeout ? "timeout" : "user input", privacy: .public)): enabled it again")
                        DispatchQueue.main.async {
                            monitor.statusMessage = "Recovered event tap after system disable"
                        }
                    }
                    // Pass the event through so the system continues to receive it
                    return Unmanaged.passUnretained(event)
                }

                return monitor.handleMouseEvent(proxy: proxy, type: type, event: event)
            },
            userInfo: Unmanaged.passUnretained(self).toOpaque()
        )
        
        guard let eventTap = eventTap else {
            // Event tap creation failed even though permissions appeared granted.
            // This usually means the permission entry is stale (app was updated).
            // The user needs to remove and re-add the app in Accessibility settings.
            needsPermissionReset = true
            Self.log.error("Cannot start protection: creating the event tap failed although Accessibility permission is granted")
            statusMessage = "Permission needs reset - remove and re-add app in Accessibility settings"
            return
        }
        
        runLoopSource = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, eventTap, 0)
        CFRunLoopAddSource(CFRunLoopGetCurrent(), runLoopSource, .commonModes)
        CGEvent.tapEnable(tap: eventTap, enable: true)
        
        isMonitoring = true
        let version = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "?"
        Self.log.notice("Protection started (DockAnchor \(version, privacy: .public)): anchor \(self.describeDisplay(uuid: self.anchorDisplayUUID), privacy: .public), Dock at \(String(describing: self.dockPosition), privacy: .public)")
        startPermissionMonitoring()
        DispatchQueue.main.async { [weak self] in
            self?.startDockWatchdog()
            self?.isActive = true
            self?.statusMessage = "Dock Anchor Active - Monitoring mouse movement"
        }
    }

    func stopMonitoring() {
        stopPermissionMonitoring()
        stopDockWatchdog()
        guard isMonitoring else { return }

        isMonitoring = false
        Self.log.notice("Protection stopped")

        tearDownEventTap(runLoop: CFRunLoopGetCurrent())

        DispatchQueue.main.async { [weak self] in
            self?.isActive = false
            self?.statusMessage = "Dock Anchor Stopped"
        }
    }

    /// Creates a temporary event tap for dock relocation when monitoring isn't active
    /// Returns true if tap was successfully created
    private func createEventTapForRelocation() -> Bool {
        guard eventTap == nil else { return false }

        let eventMask = Self.pointerMotionEventMask

        eventTap = CGEvent.tapCreate(
            tap: .cgSessionEventTap,
            place: .headInsertEventTap,
            options: .defaultTap,
            eventsOfInterest: eventMask,
            callback: { (proxy, type, event, refcon) -> Unmanaged<CGEvent>? in
                let monitor = Unmanaged<DockMonitor>.fromOpaque(refcon!).takeUnretainedValue()
                return monitor.handleMouseEvent(proxy: proxy, type: type, event: event)
            },
            userInfo: Unmanaged.passUnretained(self).toOpaque()
        )

        guard let eventTap = eventTap else {
            return false
        }

        runLoopSource = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, eventTap, 0)
        CFRunLoopAddSource(CFRunLoopGetMain(), runLoopSource, .commonModes)
        CGEvent.tapEnable(tap: eventTap, enable: true)

        return true
    }

    /// Removes the temporary event tap created for relocation
    private func removeTemporaryEventTap() {
        // Only remove if we're not in monitoring mode
        guard !isMonitoring else { return }

        tearDownEventTap(runLoop: CFRunLoopGetMain())
    }

    /// Disables the event tap and releases it for good. Only disabling it leaves the tap
    /// registered with the window server, so every stop/restart left one more behind (#2).
    private func tearDownEventTap(runLoop: CFRunLoop) {
        if let eventTap = eventTap {
            CGEvent.tapEnable(tap: eventTap, enable: false)
        }
        Self.releaseMachPort(eventTap, source: runLoopSource, from: runLoop)
        eventTap = nil
        runLoopSource = nil
    }

    /// Removes the run loop source and invalidates the port, which unregisters an event tap.
    static func releaseMachPort(_ port: CFMachPort?, source: CFRunLoopSource?, from runLoop: CFRunLoop) {
        if let source = source {
            CFRunLoopRemoveSource(runLoop, source, .commonModes)
        }
        if let port = port {
            CFMachPortInvalidate(port)
        }
    }

    /// Moves the dock to the anchored display by simulating mouse movement to the dock trigger zone
    func relocateDockToAnchoredDisplay(attempt: Int = 1) {
        guard Thread.isMainThread else {
            DispatchQueue.main.async { [weak self] in
                self?.relocateDockToAnchoredDisplay(attempt: attempt)
            }
            return
        }
        guard !relocationInFlight else {
            relocationRequestedWhileInFlight = true
            return
        }
        updateAvailableDisplays()
        let targetDisplayID = anchorDisplayID
        guard let anchorDisplay = availableDisplays.first(where: { $0.id == targetDisplayID }) else {
            Self.log.error("Cannot move the Dock back: anchor display not found")
            statusMessage = "Cannot relocate dock - anchor display not found"
            return
        }

        // Only relocate if we have multiple displays
        guard availableDisplays.count > 1 else {
            return
        }

        guard checkAccessibilityPermissions() else {
            Self.log.error("Cannot move the Dock back: Accessibility permission is missing")
            statusMessage = "Cannot relocate Dock: Accessibility permission required"
            return
        }
        // Check if dock is already on the anchored display
        if let currentDockDisplay = getCurrentDockDisplayID(), currentDockDisplay == targetDisplayID {
            DispatchQueue.main.async { [weak self] in
                self?.statusMessage = "Dock is already on \(anchorDisplay.name)"
                DispatchQueue.main.asyncAfter(deadline: .now() + 2.0) { [weak self] in
                    guard let self = self else { return }
                    if self.isActive {
                        self.statusMessage = "Dock Anchor Active - Monitoring mouse movement"
                    } else {
                        self.statusMessage = "Dock Anchor Ready"
                    }
                }
            }
            return
        }

        guard let edgePoint = exposedTriggerPoint(for: anchorDisplay) else {
            Self.log.error("Cannot move the Dock back: \(anchorDisplay.name, privacy: .public) has no exposed Dock edge")
            statusMessage = "Cannot relocate Dock: selected display has no exposed Dock edge"
            return
        }
        var approachPoint = edgePoint
        switch dockPosition {
        case .bottom: approachPoint.y -= 50
        case .left: approachPoint.x += 50
        case .right: approachPoint.x -= 50
        }

        DispatchQueue.main.async { [weak self] in
            self?.statusMessage = "Relocating dock to \(anchorDisplay.name)..."
        }

        Self.log.notice("Moving the Dock from \(self.describeDisplay(id: self.getCurrentDockDisplayID()), privacy: .public) back to \(Self.describe(name: anchorDisplay.name, id: anchorDisplay.id, frame: anchorDisplay.frame), privacy: .public), attempt \(attempt)")

        // Reserve this attempt before dispatching, so wake/unlock cannot overlap it.
        relocationInFlight = true
        isRelocating = true
        let targetUUID = anchorDisplay.uuid
        let originalPosition = CGEvent(source: nil)?.location ?? .zero
        let temporaryTapCreated = eventTap == nil && createEventTapForRelocation()
        NSCursor.hide()
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard let self = self else { return }

            // Create an event source for our synthetic events
            let eventSource = CGEventSource(stateID: .hidSystemState)

            // Warp to approach point first
            CGWarpMouseCursorPosition(approachPoint)
            Thread.sleep(forTimeInterval: 0.03)

            // Generate mouse move events toward the edge (this is what triggers dock movement)
            for i in 0..<8 {
                let progress = CGFloat(i) / 7.0
                let currentX = approachPoint.x + (edgePoint.x - approachPoint.x) * progress
                let currentY = approachPoint.y + (edgePoint.y - approachPoint.y) * progress
                let currentPoint = CGPoint(x: currentX, y: currentY)

                // Force cursor position and post event
                CGWarpMouseCursorPosition(currentPoint)
                if let moveEvent = CGEvent(mouseEventSource: eventSource, mouseType: .mouseMoved, mouseCursorPosition: currentPoint, mouseButton: .left) {
                    // Mark as our synthetic event so our tap lets it through
                    moveEvent.setIntegerValueField(.eventSourceUserData, value: self.syntheticEventMarker)
                    moveEvent.post(tap: .cghidEventTap)
                }
                Thread.sleep(forTimeInterval: 0.015)
            }

            // Hold at edge with continued events - this is where stability matters most
            for _ in 0..<8 {
                CGWarpMouseCursorPosition(edgePoint)
                if let moveEvent = CGEvent(mouseEventSource: eventSource, mouseType: .mouseMoved, mouseCursorPosition: edgePoint, mouseButton: .left) {
                    // Mark as our synthetic event so our tap lets it through
                    moveEvent.setIntegerValueField(.eventSourceUserData, value: self.syntheticEventMarker)
                    moveEvent.post(tap: .cghidEventTap)
                }
                Thread.sleep(forTimeInterval: 0.025)
            }

            // A warp generates no mouse event. Send the restored position too,
            // so the Dock clears its hover/magnification state.
            CGWarpMouseCursorPosition(originalPosition)
            if let restoreEvent = CGEvent(mouseEventSource: eventSource, mouseType: .mouseMoved,
                                          mouseCursorPosition: originalPosition, mouseButton: .left) {
                restoreEvent.setIntegerValueField(.eventSourceUserData, value: self.syntheticEventMarker)
                restoreEvent.post(tap: .cghidEventTap)
            }

            DispatchQueue.main.sync {
                self.isRelocating = false
                if temporaryTapCreated {
                    self.removeTemporaryEventTap()
                }
                NSCursor.unhide()
            }

            DispatchQueue.main.asyncAfter(deadline: .now() + 0.75) { [weak self] in
                guard let self else { return }
                self.relocationInFlight = false
                if self.relocationRequestedWhileInFlight {
                    self.relocationRequestedWhileInFlight = false
                    self.relocateDockToAnchoredDisplay()
                    return
                }
                guard self.anchorDisplayUUID == targetUUID else { return }
                let actual = self.getCurrentDockDisplayID()
                if actual == anchorDisplay.id {
                    Self.log.notice("Dock is back on \(anchorDisplay.name, privacy: .public)")
                    self.statusMessage = "Dock relocation verified on \(anchorDisplay.name)"
                } else if actual == nil {
                    Self.log.notice("Moved the Dock, but its position can't be read")
                    self.statusMessage = "Relocation attempted — Dock position unavailable"
                } else if attempt < 3 {
                    Self.log.notice("Dock is still on \(self.describeDisplay(id: actual), privacy: .public) after attempt \(attempt): retrying")
                    self.statusMessage = "Dock relocation unconfirmed — retrying..."
                    DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in
                        guard let self, self.anchorDisplayUUID == targetUUID else { return }
                        self.relocateDockToAnchoredDisplay(attempt: attempt + 1)
                    }
                } else {
                    Self.log.error("Could not move the Dock back: still on \(self.describeDisplay(id: actual), privacy: .public) after \(attempt) attempts")
                    self.statusMessage = "Could not verify Dock relocation"
                }
            }
        }
    }

    // MARK: - Diagnostic log helpers

    /// "Name (id 3, 0,0 3840x2160)" for the log.
    static func describe(name: String, id: CGDirectDisplayID, frame: CGRect) -> String {
        "\(name) (id \(id), \(Int(frame.minX)),\(Int(frame.minY)) \(Int(frame.width))x\(Int(frame.height)))"
    }

    private func describeDisplay(id: CGDirectDisplayID?) -> String {
        guard let id else { return "unknown display" }
        guard let display = availableDisplays.first(where: { $0.id == id }) else { return "display id \(id)" }
        return Self.describe(name: display.name, id: display.id, frame: display.frame)
    }

    private func describeDisplay(uuid: String) -> String {
        guard let display = availableDisplays.first(where: { $0.uuid == uuid }) else { return "a display that is not connected" }
        return Self.describe(name: display.name, id: display.id, frame: display.frame)
    }

    /// Names of the flags of a display reconfiguration, for the log.
    static func describe(flags: CGDisplayChangeSummaryFlags) -> String {
        let names: [(CGDisplayChangeSummaryFlags, String)] = [
            (.beginConfigurationFlag, "begin"), (.addFlag, "add"), (.removeFlag, "remove"),
            (.enabledFlag, "enabled"), (.disabledFlag, "disabled"), (.movedFlag, "moved"),
            (.setMainFlag, "setMain"), (.setModeFlag, "setMode"), (.mirrorFlag, "mirror"),
            (.unMirrorFlag, "unMirror"), (.desktopShapeChangedFlag, "desktopShapeChanged"),
        ]
        let found = names.filter { flags.contains($0.0) }.map(\.1)
        return found.isEmpty ? "none (\(flags.rawValue))" : found.joined(separator: "+")
    }

    // MARK: - Dock Watchdog

    private func startDockWatchdog() {
        dispatchPrecondition(condition: .onQueue(.main))
        dockWatchdogTimer?.invalidate()
        dockOffAnchorChecks = 0
        watchdogRelocationAttempts = 0
        let timer = Timer(timeInterval: dockWatchdogInterval, repeats: true) { [weak self] _ in
            self?.checkDockOnAnchorDisplay()
        }
        timer.tolerance = 0.2
        RunLoop.main.add(timer, forMode: .common)
        dockWatchdogTimer = timer
    }

    private func stopDockWatchdog() {
        let stop = { [weak self] in
            self?.dockWatchdogTimer?.invalidate()
            self?.dockWatchdogTimer = nil
        }
        if Thread.isMainThread { stop() } else { DispatchQueue.main.async(execute: stop) }
    }

    /// Moves the Dock back if it has left the anchor display. The event tap blocks the
    /// usual trigger, but the Dock can still slip away (drags, corners, other edges);
    /// without this check it would stay there until the user moved it back by hand.
    private func checkDockOnAnchorDisplay() {
        guard isMonitoring, AppSettings.shared.autoRelocateDock else { return }
        // Don't interfere with a relocation that is running or already scheduled.
        guard !isRelocating, !relocationInFlight, pendingRelocationWork == nil else { return }
        // Never move the pointer while the screen is locked: some apps work behind the
        // lock screen and treat pointer movement as user activity (#39).
        guard !Self.isScreenLocked() else { return }
        guard availableDisplays.count > 1,
              availableDisplays.contains(where: { $0.id == anchorDisplayID }) else { return }

        guard let dockDisplay = getCurrentDockDisplayID() else {
            // Position unknown: don't guess, and don't move the cursor.
            dockOffAnchorChecks = 0
            return
        }

        if dockDisplay == anchorDisplayID {
            dockOffAnchorChecks = 0
            watchdogRelocationAttempts = 0
            return
        }

        // Relocation warps the cursor; never do that while the user holds a mouse button
        // (dragging a file or window). Check again once the button is released.
        guard NSEvent.pressedMouseButtons == 0 else { return }

        dockOffAnchorChecks += 1
        // Require two consecutive sightings so a Dock that is just switching displays,
        // or a display reconfiguration in progress, doesn't trigger a relocation.
        guard dockOffAnchorChecks >= 2 else { return }
        guard watchdogRelocationAttempts < maxWatchdogRelocationAttempts else {
            if watchdogRelocationAttempts == maxWatchdogRelocationAttempts {
                watchdogRelocationAttempts += 1  // log this once
                Self.log.error("Watchdog: giving up, the Dock stays on \(self.describeDisplay(id: dockDisplay), privacy: .public)")
            }
            return
        }

        dockOffAnchorChecks = 0
        watchdogRelocationAttempts += 1
        Self.log.notice("Watchdog: Dock is on \(self.describeDisplay(id: dockDisplay), privacy: .public) instead of the anchor display")
        relocateDockToAnchoredDisplay()
    }

    /// True while the login window or lock screen is in front.
    static func isScreenLocked() -> Bool {
        guard let session = CGSessionCopyCurrentDictionary() as? [String: Any] else { return false }
        return (session["CGSSessionScreenIsLocked"] as? Bool) == true
            || (session[kCGSessionOnConsoleKey as String] as? Bool) == false
    }

    /// Returns the ID of the display whose frame contains the center of `rect`, if any.
    /// All frames are in global display coordinates (`CGDisplayBounds`, origin top-left).
    static func displayID(containingCenterOf rect: CGRect,
                          displays: [(id: CGDirectDisplayID, frame: CGRect)]) -> CGDirectDisplayID? {
        let center = CGPoint(x: rect.midX, y: rect.midY)
        return displays.first { $0.frame.contains(center) }?.id
    }

    /// Finds the Dock's display from its window at the Dock window level.
    /// Works inside the App Sandbox and without Screen Recording permission,
    /// because only window bounds and owner are read.
    private func getDockDisplayIDFromWindowList() -> CGDirectDisplayID? {
        guard let windowList = CGWindowListCopyWindowInfo([.optionAll], kCGNullWindowID) as? [[String: Any]] else {
            return nil
        }
        let dockLevel = Int(CGWindowLevelForKey(.dockWindow))
        let dockWindows = windowList.filter {
            ($0[kCGWindowOwnerName as String] as? String) == "Dock" &&
            ($0[kCGWindowLayer as String] as? Int) == dockLevel
        }
        // The Dock keeps exactly one window at this level, on the display that shows the Dock.
        // Anything else is unexpected; report "unknown" rather than guess.
        guard dockWindows.count == 1,
              let boundsDict = dockWindows[0][kCGWindowBounds as String] as? NSDictionary,
              let bounds = CGRect(dictionaryRepresentation: boundsDict as CFDictionary) else {
            return nil
        }
        return Self.displayID(containingCenterOf: bounds,
                              displays: availableDisplays.map { ($0.id, $0.frame) })
    }

    /// Gets the display ID where the dock is currently located
    private func getCurrentDockDisplayID() -> CGDirectDisplayID? {
        if let displayID = getDockDisplayIDFromWindowList() {
            return displayID
        }

        // Fallback: Accessibility API
        let dockApp = NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.dock").first

        guard dockApp != nil else { return nil }

        // Use accessibility API to find dock window position
        let dockElement = AXUIElementCreateApplication(dockApp!.processIdentifier)

        // The Dock exposes its icon strip as an AXList child, not necessarily
        // as an AXWindow. Reading AXWindows alone can return no position.
        var childrenValue: CFTypeRef?
        guard AXUIElementCopyAttributeValue(dockElement, kAXChildrenAttribute as CFString, &childrenValue) == .success,
              let children = childrenValue as? [AXUIElement] else { return nil }

        for child in children {
            var role: CFTypeRef?
            guard AXUIElementCopyAttributeValue(child, kAXRoleAttribute as CFString, &role) == .success,
                  role as? String == kAXListRole else { continue }

            var positionValue: CFTypeRef?
            var sizeValue: CFTypeRef?
            guard AXUIElementCopyAttributeValue(child, kAXPositionAttribute as CFString, &positionValue) == .success,
                  AXUIElementCopyAttributeValue(child, kAXSizeAttribute as CFString, &sizeValue) == .success,
                  let positionValue, let sizeValue,
                  CFGetTypeID(positionValue) == AXValueGetTypeID(),
                  CFGetTypeID(sizeValue) == AXValueGetTypeID() else { continue }

            var origin = CGPoint.zero
            var size = CGSize.zero
            guard AXValueGetValue(positionValue as! AXValue, .cgPoint, &origin),
                  AXValueGetValue(sizeValue as! AXValue, .cgSize, &size),
                  size.width > 0, size.height > 0 else { continue }
            let center = CGPoint(x: origin.x + size.width / 2, y: origin.y + size.height / 2)
            if let display = availableDisplays.first(where: { $0.frame.contains(center) }) {
                return display.id
            }
        }

        return nil
    }

    private func exposedTriggerPoint(for display: DisplayInfo) -> CGPoint? {
        let edge: RelocationGeometry.Edge
        let preferred: CGFloat
        switch dockPosition {
        case .bottom:
            edge = .bottom
            switch AppSettings.shared.cursorPosition {
            case .left: preferred = display.frame.minX + CGFloat(AppSettings.shared.cursorOffset)
            case .center: preferred = display.frame.midX
            case .right: preferred = display.frame.maxX - CGFloat(AppSettings.shared.cursorOffset)
            }
        case .left: edge = .left; preferred = display.frame.midY
        case .right: edge = .right; preferred = display.frame.midY
        }
        return RelocationGeometry.target(frame: display.frame,
            others: availableDisplays.filter { $0.id != display.id }.map(\.frame),
            edge: edge, preferred: preferred)
    }

    private func handleMouseEvent(proxy: CGEventTapProxy, type: CGEventType, event: CGEvent) -> Unmanaged<CGEvent>? {
        guard Self.pointerMotionEventTypes.contains(type) else {
            return Unmanaged.passUnretained(event)
        }

        // Posted restore events may arrive after relocation has ended. Let them
        // reach the Dock even when the original pointer was at a blocked edge.
        if event.getIntegerValueField(.eventSourceUserData) == syntheticEventMarker {
            return Unmanaged.passUnretained(event)
        }

        if isRelocating {
            return nil
        }

        let location = event.location

        // Check if mouse is approaching dock trigger zone on non-anchor displays
        if shouldBlockDockMovement(at: location) {
            // Block the event by not passing it through
            return nil
        }

        return Unmanaged.passUnretained(event)
    }
    
    private func shouldBlockDockMovement(at location: CGPoint) -> Bool {
        // Check if mouse is in dock trigger zone of non-anchor displays
        for display in availableDisplays {
            if display.id == anchorDisplayID { continue }
            
            // The trigger zone covers the whole edge, corners included. Hot corners on
            // this edge of other displays don't work: macOS opens the hot corner and moves
            // the Dock from the same mouse event, so it can't pass one without the other.
            if Self.dockTriggerZone(for: display.frame, dockPosition: dockPosition).contains(location) {
                if lastBlockedDisplayID != display.id {
                    lastBlockedDisplayID = display.id
                    Self.log.notice("Blocking the pointer at the Dock edge of \(display.name, privacy: .public)")
                }
                DispatchQueue.main.async { [weak self] in
                    self?.statusMessage = "Blocked dock movement attempt to \(display.name)"
                    DispatchQueue.main.asyncAfter(deadline: .now() + 2.0) { [weak self] in
                        self?.statusMessage = "Dock Anchor Active - Monitoring mouse movement"
                    }
                }
                return true
            }
        }
        
        lastBlockedDisplayID = nil
        return false
    }
    
    /// The strip along `frame`'s Dock edge where the pointer would move the Dock there,
    /// including the corners.
    static func dockTriggerZone(for frame: CGRect, dockPosition: DockPosition) -> CGRect {
        switch dockPosition {
        case .bottom: return CGRect(x: frame.minX, y: frame.maxY - 10, width: frame.width, height: 10)
        case .left: return CGRect(x: frame.minX, y: frame.minY, width: 10, height: frame.height)
        case .right: return CGRect(x: frame.maxX - 10, y: frame.minY, width: 10, height: frame.height)
        }
    }
    
    private func getAllDisplays() -> [DisplayInfo] {
        var displays: [DisplayInfo] = []
        
        let maxDisplays: UInt32 = 16
        var displayIDs = [CGDirectDisplayID](repeating: 0, count: Int(maxDisplays))
        var displayCount: UInt32 = 0
        
        let result = CGGetActiveDisplayList(maxDisplays, &displayIDs, &displayCount)
        
        guard result == .success else { return displays }
        
        let mainDisplayID = CGMainDisplayID()

        for i in 0..<Int(displayCount) {
            let displayID = displayIDs[i]
            let uuid = Self.getDisplayUUID(for: displayID)
            let serialNumber = Self.getSerialNumber(for: displayID)
            let frame = CGDisplayBounds(displayID)
            let name = getDisplayName(for: displayID)
            let isPrimary = displayID == mainDisplayID

            displays.append(DisplayInfo(id: displayID, uuid: uuid, serialNumber: serialNumber, frame: frame, name: name, isPrimary: isPrimary))
        }
        
        // Sort so primary display is first
        displays.sort { display1, display2 in
            if display1.isPrimary && !display2.isPrimary { return true }
            if !display1.isPrimary && display2.isPrimary { return false }
            return display1.frame.minX < display2.frame.minX
        }
        
        return displays
    }
    
    private func getDisplayName(for displayID: CGDirectDisplayID) -> String {
        let key = NSDeviceDescriptionKey("NSScreenNumber")
        if let screen = NSScreen.screens.first(where: {
            ($0.deviceDescription[key] as? CGDirectDisplayID) == displayID
        }) {
            let isPrimary = displayID == CGMainDisplayID()
            return isPrimary ? "\(screen.localizedName) (Primary)" : screen.localizedName
        }
        if displayID == CGMainDisplayID() { return "Primary Display" }
        let frame = CGDisplayBounds(displayID)
        let mainFrame = CGDisplayBounds(CGMainDisplayID())
        if frame.minX > mainFrame.maxX { return "Right Display" }
        if frame.maxX < mainFrame.minX { return "Left Display" }
        if frame.minY > mainFrame.maxY { return "Bottom Display" }
        if frame.maxY < mainFrame.minY { return "Top Display" }
        return "Secondary Display"
    }

    func refreshDisplays() {
        let maxDisplays: UInt32 = 16
        var displayIDs = [CGDirectDisplayID](repeating: 0, count: Int(maxDisplays))
        var displayCount: UInt32 = 0
        
        let result = CGGetActiveDisplayList(maxDisplays, &displayIDs, &displayCount)
        
        guard result == .success else {
            return
        }
        
        var newDisplays: [DisplayInfo] = []

        for i in 0..<displayCount {
            let displayID = displayIDs[Int(i)]
            let frame = CGDisplayBounds(displayID)

            // Skip displays with zero size
            if frame.width == 0 || frame.height == 0 {
                continue
            }

            let uuid = Self.getDisplayUUID(for: displayID)
            let serialNumber = Self.getSerialNumber(for: displayID)
            let name = getDisplayName(for: displayID)
            let isPrimary = displayID == CGMainDisplayID()

            newDisplays.append(DisplayInfo(
                id: displayID,
                uuid: uuid,
                serialNumber: serialNumber,
                frame: frame,
                name: name,
                isPrimary: isPrimary
            ))
        }
        
        // Sort displays: primary first, then by position
        newDisplays.sort { display1, display2 in
            if display1.isPrimary { return true }
            if display2.isPrimary { return false }
            return display1.frame.minX < display2.frame.minX
        }
        
        DispatchQueue.main.async {
            self.availableDisplays = newDisplays
            
            // Update current anchor display and validate it's still correct
            self.validateCurrentAnchorDisplay()
            self.updateAnchoredDisplayName()
        }
    }
    
    private func updateCurrentAnchorDisplay() {
        // Get the current dock position and determine which display it's on
        let dockPosition = getCurrentDockPosition()
        let currentDisplayID = getDisplayForDockPosition(dockPosition)
        
        // Find the display name for the current anchor
        if let display = availableDisplays.first(where: { $0.id == currentDisplayID }) {
            DispatchQueue.main.async {
                self.anchoredDisplay = display.name
            }
        }
    }
    
    private func getCurrentDockPosition() -> DockPosition {
        // Get the current dock position from system preferences
        let task = Process()
        task.launchPath = "/usr/bin/defaults"
        task.arguments = ["read", "com.apple.dock", "orientation"]
        
        let pipe = Pipe()
        task.standardOutput = pipe
        
        do {
            try task.run()
            task.waitUntilExit()
            
            let data = pipe.fileHandleForReading.readDataToEndOfFile()
            let output = String(data: data, encoding: .utf8) ?? ""
            let orientation = output.trimmingCharacters(in: .whitespacesAndNewlines)
            
            switch orientation {
            case "left":
                return .left
            case "right":
                return .right
            default:
                return .bottom
            }
        } catch {
            return .bottom
        }
    }
    
    private func getDisplayForDockPosition(_ position: DockPosition) -> CGDirectDisplayID {
        // For bottom dock, find which display the dock is currently on
        if position == .bottom {
            // Get the current mouse position to determine which display the dock is on
            let mouseLocation = NSEvent.mouseLocation
            let screen = NSScreen.screens.first { screen in
                let frame = screen.frame
                return mouseLocation.x >= frame.minX && mouseLocation.x <= frame.maxX &&
                       mouseLocation.y >= frame.minY && mouseLocation.y <= frame.maxY
            }
            
            if let screen = screen {
                return CGDirectDisplayID(screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? UInt32 ?? 0)
            }
        }
        
        // Fallback to main display
        return CGMainDisplayID()
    }
    
    private func setupDisplayConfigurationMonitoring() {
        // Register for display configuration changes
        CGDisplayRegisterReconfigurationCallback({ (displayID, flags, userInfo) in
            guard let userInfo = userInfo else { return }
            let monitor = Unmanaged<DockMonitor>.fromOpaque(userInfo).takeUnretainedValue()
            monitor.handleDisplayConfigurationChange(displayID: displayID, flags: flags)
        }, Unmanaged.passUnretained(self).toOpaque())
    }
    
    private func handleDisplayConfigurationChange(displayID: CGDirectDisplayID, flags: CGDisplayChangeSummaryFlags) {
        if !flags.contains(.beginConfigurationFlag) {
            Self.log.notice("Display change: id \(displayID) \(Self.describe(flags: flags), privacy: .public)")
        }
        // Handle display configuration changes
        DispatchQueue.main.async { [weak self] in
            guard let self = self else { return }

            if flags.contains(.addFlag) {
                self.statusMessage = "New display detected - updating available displays"
                self.updateAvailableDisplays()

                // Get the UUID of the specific display that was just connected
                let connectedDisplayUUID = Self.getDisplayUUID(for: displayID)

                // Check for profile auto-activation for the specific newly connected display
                var profileActivated = false
                if let profile = AppSettings.shared.findAutoActivateProfile(forDisplayUUID: connectedDisplayUUID) {
                    // Found a profile that should auto-activate for this specific display
                    // Activate if:
                    // 1. It's not the active profile, OR
                    // 2. The current anchor display doesn't match the profile's anchor
                    //    (user may have manually changed anchor while profile was "active")
                    let currentAnchorMatchesProfile = AppSettings.shared.selectedDisplayUUID == profile.anchorDisplayUUID
                    if AppSettings.shared.activeProfileID != profile.id || !currentAnchorMatchesProfile {
                        AppSettings.shared.switchToProfile(profile)
                        self.statusMessage = "Auto-activated profile: \(profile.name)"
                        profileActivated = true
                    }
                }

                // If no profile was auto-activated, handle default anchor behavior
                if !profileActivated {
                    // Check if default anchor is "Main Display" and no profile is active
                    if AppSettings.shared.activeProfileID == nil &&
                       AppSettings.shared.defaultAnchorDisplay == .main {
                        // Update to follow the current main display
                        let mainDisplayUUID = self.getMainDisplayUUID()
                        if self.anchorDisplayUUID != mainDisplayUUID {
                            self.anchorDisplayUUID = mainDisplayUUID
                            AppSettings.shared.selectedDisplayUUID = mainDisplayUUID
                            self.updateAnchoredDisplayName()
                            self.statusMessage = "Main display changed - anchoring to \(self.anchoredDisplay)"
                        }
                    } else {
                        // Check if the user's saved preference reconnected
                        let userPreferredUUID = AppSettings.shared.selectedDisplayUUID
                        let preferredDisplayNowAvailable = self.isDisplayAvailable(uuid: userPreferredUUID)

                        if preferredDisplayNowAvailable {
                            // Get the current UUID for the reconnected display (may have updated suffix)
                            if let currentUUID = self.getCurrentUUID(matching: userPreferredUUID),
                               self.anchorDisplayUUID != currentUUID {
                                // Restore the user's preferred anchor display
                                self.anchorDisplayUUID = currentUUID
                                self.updateAnchoredDisplayName()
                                self.statusMessage = "Preferred display reconnected - restoring anchor to \(self.anchoredDisplay)"

                                // Update AppSettings with the new fingerprint if it changed
                                if currentUUID != userPreferredUUID {
                                    AppSettings.shared.selectedDisplayUUID = currentUUID
                                }
                            }
                        }
                    }

                    // Auto-relocate dock if enabled (with delay to let display stabilize)
                    if AppSettings.shared.autoRelocateDock {
                        scheduleRelocation(after: 1.0)
                    }
                }

                // Reset status message after 3 seconds
                DispatchQueue.main.asyncAfter(deadline: .now() + 3.0) { [weak self] in
                    guard let self = self else { return }
                    if self.isActive {
                        self.statusMessage = "Dock Anchor Active - Monitoring mouse movement"
                    } else {
                        self.statusMessage = "Dock Anchor Ready"
                    }
                }
            } else if flags.contains(.removeFlag) {
                self.statusMessage = "Display removed - updating available displays"
                self.updateAvailableDisplays()

                // Check if the anchor display was removed (by checking if UUID is still available)
                let anchorStillAvailable = self.availableDisplays.contains { $0.uuid == self.anchorDisplayUUID }
                if !anchorStillAvailable {
                    // Temporarily switch to the default anchor display for dock blocking purposes
                    // but DON'T update AppSettings - we want to remember user's preference
                    // so we can restore it when the display is reconnected
                    let defaultUUID = self.getDefaultAnchorDisplayUUID()
                    self.anchorDisplayUUID = defaultUUID
                    self.updateAnchoredDisplayName()
                    let defaultName = AppSettings.shared.defaultAnchorDisplay == .builtIn ? "Built-in" : "Primary"
                    self.statusMessage = "Anchor display disconnected - temporarily using \(defaultName)"
                }

                // Reset status message after 3 seconds
                DispatchQueue.main.asyncAfter(deadline: .now() + 3.0) { [weak self] in
                    guard let self = self else { return }
                    if self.isActive {
                        self.statusMessage = "Dock Anchor Active - Monitoring mouse movement"
                    } else {
                        self.statusMessage = "Dock Anchor Ready"
                    }
                }
            } else if flags.contains(.enabledFlag) {
                // A display was re-enabled (e.g., monitor waking from display sleep).
                // Delay the display list refresh — firing it immediately while other displays
                // are still coming back online can cause validateCurrentAnchorDisplay() to
                // see a partial list and temporarily misdirect the anchor.
                DispatchQueue.main.asyncAfter(deadline: .now() + 2.0) { [weak self] in
                    self?.updateAvailableDisplays()
                }
            } else if flags.contains(.disabledFlag) {
                self.updateAvailableDisplays()
            } else if flags.contains(.movedFlag) || flags.contains(.desktopShapeChangedFlag) {
                // Display was moved/rearranged or desktop shape changed
                // Use a small delay to ensure we're not updating during a view render cycle
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { [weak self] in
                    guard let self = self else { return }
                    self.updateAvailableDisplays()
                    self.statusMessage = "Display arrangement updated"

                    // Force UI refresh
                    self.objectWillChange.send()

                    // Reset status message after 2 seconds
                    DispatchQueue.main.asyncAfter(deadline: .now() + 2.0) { [weak self] in
                        guard let self = self else { return }
                        if self.isActive {
                            self.statusMessage = "Dock Anchor Active - Monitoring mouse movement"
                        } else {
                            self.statusMessage = "Dock Anchor Ready"
                        }
                    }
                }
            } else if flags.contains(.setMainFlag) {
                // Primary display changed
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { [weak self] in
                    guard let self = self else { return }
                    self.updateAvailableDisplays()

                    // If default anchor is "Main Display" and no profile is active, follow the new main
                    if AppSettings.shared.activeProfileID == nil &&
                       AppSettings.shared.defaultAnchorDisplay == .main {
                        let mainDisplayUUID = self.getMainDisplayUUID()
                        if self.anchorDisplayUUID != mainDisplayUUID {
                            self.anchorDisplayUUID = mainDisplayUUID
                            AppSettings.shared.selectedDisplayUUID = mainDisplayUUID
                            self.updateAnchoredDisplayName()
                            self.statusMessage = "Main display changed - anchoring to \(self.anchoredDisplay)"

                            // Auto-relocate dock if enabled
                            if AppSettings.shared.autoRelocateDock {
                                scheduleRelocation(after: 0.5)
                            }

                            // Reset status message after 3 seconds
                            DispatchQueue.main.asyncAfter(deadline: .now() + 3.0) { [weak self] in
                                guard let self = self else { return }
                                if self.isActive {
                                    self.statusMessage = "Dock Anchor Active - Monitoring mouse movement"
                                } else {
                                    self.statusMessage = "Dock Anchor Ready"
                                }
                            }
                        }
                    }
                }
            } else if flags.contains(.setModeFlag) {
                // Display mode changed
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { [weak self] in
                    self?.updateAvailableDisplays()
                }
            }
        }
    }
    
    deinit {
        // Ensure we're on the main thread for cleanup
        if Thread.isMainThread {
            stopMonitoring()
        } else {
            DispatchQueue.main.sync { [weak self] in
                self?.stopMonitoring()
            }
        }
        
        // Remove display configuration callback
        CGDisplayRemoveReconfigurationCallback({ (displayID, flags, userInfo) in
            guard let userInfo = userInfo else { return }
            let monitor = Unmanaged<DockMonitor>.fromOpaque(userInfo).takeUnretainedValue()
            monitor.handleDisplayConfigurationChange(displayID: displayID, flags: flags)
        }, Unmanaged.passUnretained(self).toOpaque())
        
        cancellables.removeAll()
        NotificationCenter.default.removeObserver(self)
    }
} 