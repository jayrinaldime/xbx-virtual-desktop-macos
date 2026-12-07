import Foundation

enum ProfileStoreTests {
    private static func check(_ condition: Bool, _ message: String) {
        if !condition {
            fputs("FAIL [ProfileStoreTests]: \(message)\n", stderr)
            exit(1)
        }
    }

    static func runAll() {
        testDefaultSeedingAndActivePersistence()
        testJSONRoundTripPersistence()
        testCRUDAndErrorHandling()
        testCycleProfileWraparound()
        print("[PASS] ProfileStoreTests (seeding, JSON round-trip, CRUD, _active.json, wraparound)")
    }

    private static func makeTempDir(tag: String) -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent(
                "svd_profile_tests_\(tag)_\(UUID().uuidString)", isDirectory: true)
        return dir
    }

    private static func cleanup(_ url: URL) {
        try? FileManager.default.removeItem(at: url)
    }

    private static func testDefaultSeedingAndActivePersistence() {
        let dir = makeTempDir(tag: "seed")
        defer { cleanup(dir) }

        let store = ProfileStore(directoryURL: dir)
        let profiles = store.listProfiles()
        check(profiles.count == 3, "expected 3 seeded default profiles, got \(profiles.count)")

        let names = Set(profiles.map(\.name))
        check(names.contains("coding_and_media_mixed"), "missing coding_and_media_mixed preset")
        check(names.contains("deep_focus_virtual_only"), "missing deep_focus_virtual_only preset")
        check(
            names.contains("triple_cockpit_virtual_only"),
            "missing triple_cockpit_virtual_only preset"
        )

        let active = store.loadActiveProfile()
        check(
            active.name == "coding_and_media_mixed",
            "default active profile should be coding_and_media_mixed, got \(active.name)"
        )
        check(active.displayMode == .mixed, "coding_and_media_mixed should be mixed mode")

        let activeFile = dir.appendingPathComponent(ProfileStore.activePointerFilename)
        check(
            FileManager.default.fileExists(atPath: activeFile.path),
            "_active.json should exist on disk"
        )

        // Switching active profile persists across a fresh ProfileStore instance.
        do {
            let switched = try store.setActiveProfile(name: "triple_cockpit_virtual_only")
            check(switched.displayMode == .virtualOnly, "triple cockpit is virtual_only")
            check(switched.displays.count == 3, "triple cockpit has 3 displays")
        } catch {
            check(false, "setActiveProfile threw unexpectedly: \(error)")
        }

        let reloadedStore = ProfileStore(directoryURL: dir)
        check(
            reloadedStore.loadActiveProfile().name == "triple_cockpit_virtual_only",
            "_active.json persisted across ProfileStore reload"
        )
    }

    private static func testJSONRoundTripPersistence() {
        let dir = makeTempDir(tag: "roundtrip")
        defer { cleanup(dir) }

        let store = ProfileStore(directoryURL: dir)
        let custom = WorkspaceProfile(
            name: "flight_dev_custom",
            displayMode: .virtualOnly,
            trackingMode: .hybridSixDoF,
            primaryVirtualDisplayID: "main_curved",
            workspaceZoomScale: 1.15,
            displays: [
                VirtualScreenSpec(
                    id: "main_curved",
                    label: "Curved Widescreen",
                    logicalWidth: 2560,
                    logicalHeight: 1080,
                    hiDPI: true,
                    refreshHz: 90.0,
                    widthM: 1.45,
                    curveRadiusM: 1.85,
                    anchorPosM: [-0.12, 0.24, -1.62],
                    anchorEulerDeg: [2.5, -5.0, 0.0],
                    autoFaceUser: true,
                    anchorLocked: true,
                    layout2DHint: Layout2DHint(relation: "above", target: "physical_main")
                ),
                VirtualScreenSpec(
                    id: "side_portrait",
                    label: "Portrait Docs",
                    logicalWidth: 900,
                    logicalHeight: 1600,
                    hiDPI: false,
                    refreshHz: 60.0,
                    widthM: 0.54,
                    curveRadiusM: 0.0,
                    anchorPosM: [0.95, 0.22, -1.42],
                    anchorEulerDeg: [-22.0, -3.5, 1.0],
                    autoFaceUser: false,
                    anchorLocked: false,
                    layout2DHint: Layout2DHint(relation: "right_of", target: "main_curved")
                ),
            ]
        )

        do {
            try store.saveProfile(custom)
            let reloadedStore = ProfileStore(directoryURL: dir)
            let loaded = try reloadedStore.loadProfile(named: "flight_dev_custom")
            check(loaded == custom, "JSON round-trip profile mismatch")
        } catch {
            check(false, "JSON round-trip threw unexpectedly: \(error)")
        }
    }

    private static func testCRUDAndErrorHandling() {
        let dir = makeTempDir(tag: "crud")
        defer { cleanup(dir) }

        let store = ProfileStore(directoryURL: dir)

        // Duplicate existing profile.
        do {
            let dup = try store.duplicateProfile(
                named: "deep_focus_virtual_only",
                as: "deep_focus_copy"
            )
            check(dup.name == "deep_focus_copy", "duplicated profile name updated")
            check(dup.displays.count == 1, "duplicated profile preserves displays")
            check(store.listProfiles().count == 4, "profile count increased to 4")
        } catch {
            check(false, "duplicateProfile threw unexpectedly: \(error)")
        }

        // Duplicate into existing name must fail with .profileAlreadyExists.
        do {
            _ = try store.duplicateProfile(
                named: "deep_focus_virtual_only",
                as: "deep_focus_copy"
            )
            check(false, "duplicateProfile should have failed for existing target")
        } catch let err as ProfileStoreError {
            check(
                err == .profileAlreadyExists("deep_focus_copy"),
                "expected profileAlreadyExists, got \(err)"
            )
        } catch {
            check(false, "unexpected error type: \(error)")
        }

        // Invalid names rejected.
        for badName in ["", "   ", "_active", "../escape", "a/b", ".hidden"] {
            let badProfile = WorkspaceProfile(name: badName, displays: [])
            do {
                try store.saveProfile(badProfile)
                check(false, "invalid profile name '\(badName)' should have been rejected")
            } catch let err as ProfileStoreError {
                check(err == .invalidName(badName), "expected invalidName for '\(badName)'")
            } catch {
                check(false, "unexpected error for '\(badName)': \(error)")
            }
        }

        // Deleting active profile advances _active.json to a remaining profile.
        do {
            _ = try store.setActiveProfile(name: "deep_focus_copy")
            try store.deleteProfile(name: "deep_focus_copy")
            check(store.listProfiles().count == 3, "count back to 3 after delete")
            check(
                store.loadActiveProfile().name != "deep_focus_copy",
                "active profile updated after deleting active"
            )
        } catch {
            check(false, "delete active profile failed: \(error)")
        }

        // Deleting missing profile throws .profileNotFound.
        do {
            try store.deleteProfile(name: "does_not_exist")
            check(false, "deleting missing profile should throw")
        } catch let err as ProfileStoreError {
            check(err == .profileNotFound("does_not_exist"), "expected profileNotFound")
        } catch {
            check(false, "unexpected error: \(error)")
        }

        // Refuses to delete the last remaining profile.
        do {
            try store.deleteProfile(name: "deep_focus_virtual_only")
            try store.deleteProfile(name: "triple_cockpit_virtual_only")
            check(store.listProfiles().count == 1, "1 profile remaining")
        } catch {
            check(false, "deleting down to 1 profile failed: \(error)")
        }

        do {
            try store.deleteProfile(name: "coding_and_media_mixed")
            check(false, "deleting last remaining profile should throw")
        } catch let err as ProfileStoreError {
            check(err == .cannotDeleteLastProfile, "expected cannotDeleteLastProfile, got \(err)")
        } catch {
            check(false, "unexpected error: \(error)")
        }
    }

    private static func testCycleProfileWraparound() {
        let dir = makeTempDir(tag: "cycle")
        defer { cleanup(dir) }

        let store = ProfileStore(directoryURL: dir)
        let sortedNames = store.listProfiles().map(\.name)
        check(
            sortedNames == [
                "coding_and_media_mixed",
                "deep_focus_virtual_only",
                "triple_cockpit_virtual_only",
            ],
            "profiles sorted deterministically: \(sortedNames)"
        )

        do {
            _ = try store.setActiveProfile(name: sortedNames[0])

            let next1 = try store.cycleProfile(delta: 1)
            check(next1.name == sortedNames[1], "cycle +1 -> index 1")

            let next2 = try store.cycleProfile(delta: 1)
            check(next2.name == sortedNames[2], "cycle +1 -> index 2")

            // Wraparound forward past end -> index 0.
            let wrappedFwd = try store.cycleProfile(delta: 1)
            check(wrappedFwd.name == sortedNames[0], "cycle +1 wraparound -> index 0")

            // Wraparound backward before start -> index 2.
            let wrappedBack = try store.cycleProfile(delta: -1)
            check(wrappedBack.name == sortedNames[2], "cycle -1 wraparound -> index 2")

            // Large negative delta (-5 from index 2 -> (2 - 5) mod 3 = 0).
            let largeBack = try store.cycleProfile(delta: -5)
            check(largeBack.name == sortedNames[0], "cycle -5 -> index 0")

            // Verify persisted in _active.json.
            let freshStore = ProfileStore(directoryURL: dir)
            check(
                freshStore.loadActiveProfile().name == sortedNames[0],
                "cycled active profile persisted in _active.json"
            )
        } catch {
            check(false, "cycleProfile threw unexpectedly: \(error)")
        }
    }
}
