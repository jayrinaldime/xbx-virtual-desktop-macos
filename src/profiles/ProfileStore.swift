import Foundation

public enum ProfileStoreError: Error, Equatable, CustomStringConvertible, Sendable {
    case invalidName(String)
    case profileNotFound(String)
    case profileAlreadyExists(String)
    case cannotDeleteLastProfile
    case ioError(String)

    public var description: String {
        switch self {
        case .invalidName(let name):
            return "Invalid profile name: '\(name)'"
        case .profileNotFound(let name):
            return "Workspace profile not found: '\(name)'"
        case .profileAlreadyExists(let name):
            return "Workspace profile already exists: '\(name)'"
        case .cannotDeleteLastProfile:
            return "Cannot delete the last remaining workspace profile"
        case .ioError(let message):
            return "Profile store I/O error: \(message)"
        }
    }
}

private struct ActiveProfilePointer: Codable, Equatable {
    var activeProfile: String

    enum CodingKeys: String, CodingKey {
        case activeProfile = "active_profile"
    }
}

public final class ProfileStore {
    public static let activePointerFilename = "_active.json"

    public let directoryURL: URL
    private let fileManager: FileManager
    private let encoder: JSONEncoder
    private let decoder: JSONDecoder

    public init(directoryURL: URL = ProfileStore.defaultDirectoryURL()) {
        self.directoryURL = directoryURL
        self.fileManager = FileManager.default
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        self.encoder = enc
        self.decoder = JSONDecoder()
        seedDefaultProfilesIfNeeded()
    }

    /// Default profiles directory: uses `<cwd>/config/desktop_profiles` when launched from a
    /// writable workspace directory, or `~/Library/Application Support/SpatialVirtualDesktop/desktop_profiles`
    /// when launched from Finder (where `cwd` is read-only `/`).
    public static func defaultDirectoryURL() -> URL {
        let fm = FileManager.default
        let cwdPath = fm.currentDirectoryPath
        if cwdPath != "/" && fm.isWritableFile(atPath: cwdPath) {
            return URL(fileURLWithPath: cwdPath, isDirectory: true)
                .appendingPathComponent("config/desktop_profiles", isDirectory: true)
        }
        if let appSupport = fm.urls(for: .applicationSupportDirectory, in: .userDomainMask).first {
            return
                appSupport
                .appendingPathComponent("SpatialVirtualDesktop/desktop_profiles", isDirectory: true)
        }
        return fm.homeDirectoryForCurrentUser
            .appendingPathComponent(
                "Library/Application Support/SpatialVirtualDesktop/desktop_profiles",
                isDirectory: true
            )
    }

    /// Returns all valid saved profiles sorted deterministically by name.
    public func listProfiles() -> [WorkspaceProfile] {
        seedDefaultProfilesIfNeeded()
        return loadAllProfilesFromDisk()
    }

    /// Loads a specific profile by name.
    public func loadProfile(named name: String) throws -> WorkspaceProfile {
        try validateProfileName(name)
        let url = profileFileURL(for: name)
        guard fileManager.fileExists(atPath: url.path) else {
            throw ProfileStoreError.profileNotFound(name)
        }
        do {
            let data = try Data(contentsOf: url)
            return try decoder.decode(WorkspaceProfile.self, from: data)
        } catch {
            throw ProfileStoreError.ioError(
                "Failed to read '\(name)': \(error.localizedDescription)")
        }
    }

    /// Loads the active profile referenced by `_active.json`, falling back to the first profile.
    public func loadActiveProfile() -> WorkspaceProfile {
        seedDefaultProfilesIfNeeded()

        if let activeName = readActiveProfileName(),
            let active = try? loadProfile(named: activeName)
        {
            return active
        }

        let profiles = loadAllProfilesFromDisk()
        if let first = profiles.first {
            try? writeActiveProfileName(first.name)
            return first
        }

        let fallback = WorkspaceProfile.codingAndMediaMixed()
        try? saveProfile(fallback)
        try? writeActiveProfileName(fallback.name)
        return fallback
    }

    /// Atomically persists a profile to `<directoryURL>/<profile.name>.json`.
    public func saveProfile(_ profile: WorkspaceProfile) throws {
        try validateProfileName(profile.name)
        try ensureDirectoryExists()
        let url = profileFileURL(for: profile.name)
        do {
            let data = try encoder.encode(profile)
            try data.write(to: url, options: .atomic)
        } catch {
            throw ProfileStoreError.ioError(
                "Failed to save '\(profile.name)': \(error.localizedDescription)"
            )
        }
    }

    /// Deletes a profile by name, refusing to delete the final remaining profile.
    public func deleteProfile(name: String) throws {
        try validateProfileName(name)
        let url = profileFileURL(for: name)
        guard fileManager.fileExists(atPath: url.path) else {
            throw ProfileStoreError.profileNotFound(name)
        }

        let existing = loadAllProfilesFromDisk()
        if existing.count <= 1 {
            throw ProfileStoreError.cannotDeleteLastProfile
        }

        do {
            try fileManager.removeItem(at: url)
        } catch {
            throw ProfileStoreError.ioError(
                "Failed to delete '\(name)': \(error.localizedDescription)"
            )
        }

        if readActiveProfileName() == name {
            if let replacement = loadAllProfilesFromDisk().first {
                try writeActiveProfileName(replacement.name)
            }
        }
    }

    /// Duplicates an existing profile under a new unique name and persists it.
    public func duplicateProfile(named source: String, as newName: String) throws
        -> WorkspaceProfile
    {
        try validateProfileName(source)
        try validateProfileName(newName)

        var copy = try loadProfile(named: source)
        let targetURL = profileFileURL(for: newName)
        if fileManager.fileExists(atPath: targetURL.path) {
            throw ProfileStoreError.profileAlreadyExists(newName)
        }

        copy.name = newName
        try saveProfile(copy)
        return copy
    }

    /// Marks an existing profile as active in `_active.json` and returns it.
    @discardableResult
    public func setActiveProfile(name: String) throws -> WorkspaceProfile {
        let profile = try loadProfile(named: name)
        try writeActiveProfileName(profile.name)
        return profile
    }

    /// Cycles the active profile forward (`delta > 0`) or backward (`delta < 0`) with wraparound.
    @discardableResult
    public func cycleProfile(delta: Int) throws -> WorkspaceProfile {
        let profiles = listProfiles()
        guard !profiles.isEmpty else {
            throw ProfileStoreError.profileNotFound("<empty>")
        }

        let currentName = readActiveProfileName()
        let currentIndex = profiles.firstIndex(where: { $0.name == currentName }) ?? 0
        let count = profiles.count
        let nextIndex = ((currentIndex + delta) % count + count) % count
        let nextProfile = profiles[nextIndex]
        try writeActiveProfileName(nextProfile.name)
        return nextProfile
    }

    // MARK: - Private Helpers

    private func seedDefaultProfilesIfNeeded() {
        guard (try? ensureDirectoryExists()) != nil else { return }
        if !loadAllProfilesFromDisk().isEmpty {
            return
        }

        let defaults = WorkspaceProfile.defaultProfiles()
        for profile in defaults {
            try? saveProfile(profile)
        }
        if let first = defaults.first {
            try? writeActiveProfileName(first.name)
        }
    }

    private func ensureDirectoryExists() throws {
        if !fileManager.fileExists(atPath: directoryURL.path) {
            do {
                try fileManager.createDirectory(
                    at: directoryURL,
                    withIntermediateDirectories: true
                )
            } catch {
                throw ProfileStoreError.ioError(
                    "Failed to create directory '\(directoryURL.path)': \(error.localizedDescription)"
                )
            }
        }
    }

    private func validateProfileName(_ name: String) throws {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
            trimmed == name,
            !name.hasPrefix("_"),
            !name.contains("/"),
            !name.contains("\\"),
            !name.contains(".."),
            !name.hasPrefix(".")
        else {
            throw ProfileStoreError.invalidName(name)
        }
    }

    private func profileFileURL(for name: String) -> URL {
        directoryURL.appendingPathComponent("\(name).json", isDirectory: false)
    }

    private func activePointerURL() -> URL {
        directoryURL.appendingPathComponent(Self.activePointerFilename, isDirectory: false)
    }

    private func readActiveProfileName() -> String? {
        let url = activePointerURL()
        guard let data = try? Data(contentsOf: url),
            let pointer = try? decoder.decode(ActiveProfilePointer.self, from: data)
        else {
            return nil
        }
        return pointer.activeProfile
    }

    private func writeActiveProfileName(_ name: String) throws {
        try ensureDirectoryExists()
        let pointer = ActiveProfilePointer(activeProfile: name)
        do {
            let data = try encoder.encode(pointer)
            try data.write(to: activePointerURL(), options: .atomic)
        } catch {
            throw ProfileStoreError.ioError(
                "Failed to write \(Self.activePointerFilename): \(error.localizedDescription)"
            )
        }
    }

    private func loadAllProfilesFromDisk() -> [WorkspaceProfile] {
        guard
            let entries = try? fileManager.contentsOfDirectory(
                at: directoryURL,
                includingPropertiesForKeys: nil,
                options: [.skipsHiddenFiles]
            )
        else {
            return []
        }

        var profiles: [WorkspaceProfile] = []
        for url in entries {
            guard url.pathExtension.lowercased() == "json" else { continue }
            guard url.lastPathComponent != Self.activePointerFilename else { continue }
            guard let data = try? Data(contentsOf: url),
                let profile = try? decoder.decode(WorkspaceProfile.self, from: data)
            else {
                continue
            }
            profiles.append(profile)
        }

        return profiles.sorted {
            $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending
        }
    }
}
