//
//  AppSettings.swift
//  DockAnchor
//
//  Created by Bradley Wyatt on 7/2/25.
//

import Foundation
import SwiftUI
import ServiceManagement

enum AppTheme: String, CaseIterable {
    case system = "System"
    case light = "Light"
    case dark = "Dark"

    var colorScheme: ColorScheme? {
        switch self {
        case .system: return nil
        case .light: return .light
        case .dark: return .dark
        }
    }
}

enum DefaultAnchorDisplay: String, CaseIterable {
    case builtIn = "Built-in Display"
    case main = "Main Display"
}

// MARK: - Profile Model
struct DockProfile: Identifiable, Codable, Equatable {
    var id: UUID
    var name: String
    var anchorDisplayUUID: String
    var createdAt: Date
    var autoActivate: Bool  // Auto-activate when anchor display connects

    init(id: UUID = UUID(), name: String, anchorDisplayUUID: String, createdAt: Date = Date(), autoActivate: Bool = false) {
        self.id = id
        self.name = name
        self.anchorDisplayUUID = anchorDisplayUUID
        self.createdAt = createdAt
        self.autoActivate = autoActivate
    }

    // Custom decoder to handle migration from profiles without autoActivate field
    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(UUID.self, forKey: .id)
        name = try container.decode(String.self, forKey: .name)
        anchorDisplayUUID = try container.decode(String.self, forKey: .anchorDisplayUUID)
        createdAt = try container.decode(Date.self, forKey: .createdAt)
        autoActivate = try container.decodeIfPresent(Bool.self, forKey: .autoActivate) ?? false
    }
}

enum CursorXPosition: String, CaseIterable {
    case left = "Left"
    case center = "Center"
    case right = "Right"
}

class AppSettings: ObservableObject {
    static let shared = AppSettings()

    @Published var startAtLogin: Bool {
        didSet {
            guard !isRevertingLoginItem else { return }
            UserDefaults.standard.set(startAtLogin, forKey: "startAtLogin")
            updateLoginItem()
        }
    }
    /// Set while the switch is put back after a failed (un)registration.
    private var isRevertingLoginItem = false
    
    @Published var runInBackground: Bool {
        didSet {
            UserDefaults.standard.set(runInBackground, forKey: "runInBackground")
        }
    }
    
    @Published var showStatusIcon: Bool {
        didSet {
            UserDefaults.standard.set(showStatusIcon, forKey: "showStatusIcon")
            NotificationCenter.default.post(name: .statusIconVisibilityChanged, object: showStatusIcon)
        }
    }
    
    @Published var hideFromDock: Bool {
        didSet {
            UserDefaults.standard.set(hideFromDock, forKey: "hideFromDock")
            if oldValue != hideFromDock {
                // Notify the app to update activation policy
                NotificationCenter.default.post(name: .dockVisibilityChanged, object: hideFromDock)
            }
        }
    }

    @Published var autoRelocateDock: Bool {
        didSet {
            UserDefaults.standard.set(autoRelocateDock, forKey: "autoRelocateDock")
        }
    }

    /// Cursor movement after wake/unlock is opt-in; passive protection stays active.
    @Published var relocateAfterWake: Bool {
        didSet {
            UserDefaults.standard.set(relocateAfterWake, forKey: "relocateAfterWake")
        }
    }

    @Published var defaultAnchorDisplay: DefaultAnchorDisplay {
        didSet {
            UserDefaults.standard.set(defaultAnchorDisplay.rawValue, forKey: "defaultAnchorDisplay")
            NotificationCenter.default.post(name: .defaultAnchorDisplayChanged, object: defaultAnchorDisplay)
        }
    }

    @Published var appTheme: AppTheme {
        didSet {
            UserDefaults.standard.set(appTheme.rawValue, forKey: "appTheme")
        }
    }

    @Published var cursorPosition: CursorXPosition {
        didSet {
            UserDefaults.standard.set(cursorPosition.rawValue, forKey: "cursorPosition")
        }
    }

    @Published var cursorOffset: Double {
        didSet {
            UserDefaults.standard.set(cursorOffset, forKey: "cursorOffset")
        }
    }

    // MARK: - Profiles
    @Published var profiles: [DockProfile] = [] {
        didSet {
            saveProfiles()
        }
    }

    @Published var activeProfileID: UUID? {
        didSet {
            if let idString = activeProfileID?.uuidString {
                UserDefaults.standard.set(idString, forKey: "activeProfileID")
            } else {
                UserDefaults.standard.removeObject(forKey: "activeProfileID")
            }
        }
    }

    /// The currently active profile (if any)
    var activeProfile: DockProfile? {
        guard let activeID = activeProfileID else { return nil }
        return profiles.first { $0.id == activeID }
    }

    /// Hardware UUID of the selected anchor display (stable across reboots/cable swaps)
    @Published var selectedDisplayUUID: String {
        didSet {
            UserDefaults.standard.set(selectedDisplayUUID, forKey: "selectedDisplayUUID")
            NotificationCenter.default.post(name: .anchorDisplayChanged, object: selectedDisplayUUID)
        }
    }

    /// Display ID for runtime use - computed from UUID via DockMonitor
    var selectedDisplayID: CGDirectDisplayID {
        get {
            return DockMonitor.shared.getDisplayID(forUUID: selectedDisplayUUID) ?? CGMainDisplayID()
        }
        set {
            // When setting by ID, look up the UUID
            if let uuid = DockMonitor.shared.getDisplayUUID(forID: newValue) {
                selectedDisplayUUID = uuid
            }
        }
    }
    
    // MARK: - Migration from the original bundle identifier

    /// Bundle identifier of the original app (bwya77/DockAnchor, up to 2.2.1).
    static let legacyBundleIdentifier = "bwyatt.DockAnchor"
    private static let legacyMigrationDoneKey = "didMigrateLegacySettings"

    /// Copies DockAnchor's own settings from `legacy` into `defaults`. Keys that already
    /// exist in `defaults` are kept, and system keys (window frames, status item
    /// positions) are skipped. Returns the copied keys.
    @discardableResult
    static func migrateLegacySettings(from legacy: [String: Any], into defaults: UserDefaults) -> [String] {
        let systemPrefixes = ["NS", "Apple", "com.apple."]
        var copied: [String] = []
        for (key, value) in legacy.sorted(by: { $0.key < $1.key }) {
            guard !systemPrefixes.contains(where: { key.hasPrefix($0) }),
                  defaults.object(forKey: key) == nil else { continue }
            defaults.set(value, forKey: key)
            copied.append(key)
        }
        return copied
    }

    /// One-time import of settings saved under the original bundle identifier, so
    /// changing the identifier keeps the user's anchor display, profiles and options.
    /// Re-registers "Start at Login", which macOS tracks per bundle identifier.
    private static func migrateFromLegacyBundleIdentifierIfNeeded() {
        let defaults = UserDefaults.standard
        guard Bundle.main.bundleIdentifier != legacyBundleIdentifier,
              !defaults.bool(forKey: legacyMigrationDoneKey) else { return }
        defaults.set(true, forKey: legacyMigrationDoneKey)

        let legacyDomain = legacyBundleIdentifier as CFString
        guard let keys = CFPreferencesCopyKeyList(legacyDomain, kCFPreferencesCurrentUser, kCFPreferencesAnyHost) as? [String],
              !keys.isEmpty,
              let legacy = CFPreferencesCopyMultiple(keys as CFArray, legacyDomain,
                                                     kCFPreferencesCurrentUser, kCFPreferencesAnyHost) as? [String: Any]
        else { return }

        migrateLegacySettings(from: legacy, into: defaults)

        if (legacy["startAtLogin"] as? Bool) == true, SMAppService.mainApp.status != .enabled {
            try? SMAppService.mainApp.register()
        }
    }

    init() {
        Self.migrateFromLegacyBundleIdentifierIfNeeded()

        // Check actual login item status from system
        let actualLoginStatus = SMAppService.mainApp.status == .enabled
        self.startAtLogin = actualLoginStatus
        
        self.runInBackground = UserDefaults.standard.object(forKey: "runInBackground") as? Bool ?? true
        self.showStatusIcon = UserDefaults.standard.object(forKey: "showStatusIcon") as? Bool ?? true
        self.hideFromDock = UserDefaults.standard.object(forKey: "hideFromDock") as? Bool ?? false
        self.autoRelocateDock = UserDefaults.standard.object(forKey: "autoRelocateDock") as? Bool ?? true
        self.relocateAfterWake = UserDefaults.standard.object(forKey: "relocateAfterWake") as? Bool ?? false

        // Get saved default anchor display or default to main display
        let savedDefaultAnchor = UserDefaults.standard.string(forKey: "defaultAnchorDisplay") ?? "Main Display"
        self.defaultAnchorDisplay = DefaultAnchorDisplay(rawValue: savedDefaultAnchor) ?? .main

        // Get saved theme or default to system
        let savedTheme = UserDefaults.standard.string(forKey: "appTheme") ?? "System"
        self.appTheme = AppTheme(rawValue: savedTheme) ?? .system

        // Get saved cursor position or default to center
        let savedPosition = UserDefaults.standard.string(forKey: "cursorPosition") ?? "Center"
        self.cursorPosition = CursorXPosition(rawValue: savedPosition) ?? .center
        
        // Get saved cursor offset or default to 50 pixels
        self.cursorOffset = UserDefaults.standard.object(forKey: "cursorOffset") as? Double ?? 50.0

        // Load saved profiles
        self.profiles = Self.loadProfiles()

        // Load active profile ID
        if let activeIDString = UserDefaults.standard.string(forKey: "activeProfileID"),
           let activeID = UUID(uuidString: activeIDString) {
            self.activeProfileID = activeID
        } else {
            self.activeProfileID = nil
        }

        // Get saved display UUID, with migration from old display ID storage
        if let savedUUID = UserDefaults.standard.string(forKey: "selectedDisplayUUID") {
            self.selectedDisplayUUID = savedUUID
        } else if let oldDisplayID = UserDefaults.standard.object(forKey: "selectedDisplayID") as? Int {
            // Migrate from old display ID to UUID
            let displayID = CGDirectDisplayID(oldDisplayID)
            if let uuid = CGDisplayCreateUUIDFromDisplayID(displayID) {
                let uuidRef = uuid.takeRetainedValue()
                self.selectedDisplayUUID = CFUUIDCreateString(nil, uuidRef) as String
            } else {
                // Fallback to main display UUID
                self.selectedDisplayUUID = Self.getMainDisplayUUID()
            }
        } else {
            // Default to main display UUID
            self.selectedDisplayUUID = Self.getMainDisplayUUID()
        }
        
        // Sync UserDefaults with actual system state
        UserDefaults.standard.set(actualLoginStatus, forKey: "startAtLogin")
    }
    
    private func updateLoginItem() {
        do {
            if startAtLogin {
                try SMAppService.mainApp.register()
            } else {
                try SMAppService.mainApp.unregister()
            }
        } catch {
            // Registration failed (e.g. not approved in Login Items): show the real
            // state instead of leaving the switch on (from sbarer/DockAnchor).
            print("Failed to update login item: \(error) - reverting the switch")
            let actual = SMAppService.mainApp.status == .enabled
            isRevertingLoginItem = true
            startAtLogin = actual
            isRevertingLoginItem = false
            UserDefaults.standard.set(actual, forKey: "startAtLogin")
        }
    }

    /// Gets the hardware UUID for the main display
    private static func getMainDisplayUUID() -> String {
        let mainDisplayID = CGMainDisplayID()
        if let uuid = CGDisplayCreateUUIDFromDisplayID(mainDisplayID) {
            let uuidRef = uuid.takeRetainedValue()
            return CFUUIDCreateString(nil, uuidRef) as String
        }
        return "DisplayID-\(mainDisplayID)"
    }

    // MARK: - Profile Management

    /// Creates a new profile with the current anchor display
    func createProfile(name: String, autoActivate: Bool = false) -> DockProfile {
        let profile = DockProfile(name: name, anchorDisplayUUID: selectedDisplayUUID, autoActivate: autoActivate)
        profiles.append(profile)
        return profile
    }

    /// Updates an existing profile
    func updateProfile(_ profile: DockProfile) {
        if let index = profiles.firstIndex(where: { $0.id == profile.id }) {
            profiles[index] = profile
        }
    }

    /// Deletes a profile
    func deleteProfile(_ profile: DockProfile) {
        profiles.removeAll { $0.id == profile.id }
        if activeProfileID == profile.id {
            activeProfileID = nil
        }
    }

    /// Switches to a profile, updating the anchor display
    func switchToProfile(_ profile: DockProfile) {
        activeProfileID = profile.id
        selectedDisplayUUID = profile.anchorDisplayUUID

        // Trigger dock relocation if enabled
        if autoRelocateDock {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) {
                DockMonitor.shared.relocateDockToAnchoredDisplay()
            }
        }
    }

    /// Deactivates the current profile (keeps current display setting)
    func deactivateProfile() {
        activeProfileID = nil
    }

    /// Saves the current display setting to the active profile
    func saveCurrentToActiveProfile() {
        guard let activeID = activeProfileID,
              let index = profiles.firstIndex(where: { $0.id == activeID }) else { return }
        profiles[index].anchorDisplayUUID = selectedDisplayUUID
    }

    /// Finds a profile that should auto-activate for the given display UUID
    /// Uses flexible matching to handle migration from old UUID-only format to new UUID+Serial format
    func findAutoActivateProfile(forDisplayUUID uuid: String) -> DockProfile? {
        // First try exact match
        if let exactMatch = profiles.first(where: { $0.autoActivate && $0.anchorDisplayUUID == uuid }) {
            return exactMatch
        }

        // Try flexible matching - extract base UUID (before -SN or -V suffix)
        let baseUUID = extractBaseUUID(from: uuid)

        return profiles.first { profile in
            guard profile.autoActivate else { return false }
            let profileBaseUUID = extractBaseUUID(from: profile.anchorDisplayUUID)
            return profileBaseUUID == baseUUID
        }
    }

    /// Extracts the base UUID portion from a fingerprint (removes -SN or -V suffixes)
    private func extractBaseUUID(from fingerprint: String) -> String {
        // Check for -SN suffix (serial number)
        if let snRange = fingerprint.range(of: "-SN") {
            return String(fingerprint[..<snRange.lowerBound])
        }
        // Check for -V suffix (vendor/model)
        if let vRange = fingerprint.range(of: "-V") {
            return String(fingerprint[..<vRange.lowerBound])
        }
        return fingerprint
    }

    // MARK: - Profile Persistence

    private func saveProfiles() {
        do {
            let data = try JSONEncoder().encode(profiles)
            UserDefaults.standard.set(data, forKey: "dockProfiles")
        } catch {
            print("Failed to save profiles: \(error)")
        }
    }

    private static func loadProfiles() -> [DockProfile] {
        guard let data = UserDefaults.standard.data(forKey: "dockProfiles") else {
            return []
        }
        do {
            return try JSONDecoder().decode([DockProfile].self, from: data)
        } catch {
            print("Failed to load profiles: \(error)")
            return []
        }
    }
}

extension Notification.Name {
    static let statusIconVisibilityChanged = Notification.Name("statusIconVisibilityChanged")
    static let anchorDisplayChanged = Notification.Name("anchorDisplayChanged")
    static let dockVisibilityChanged = Notification.Name("dockVisibilityChanged")
    static let showMainWindowRequested = Notification.Name("showMainWindowRequested")
    static let displaysDidChange = Notification.Name("displaysDidChange")
    static let defaultAnchorDisplayChanged = Notification.Name("defaultAnchorDisplayChanged")
} 