import Foundation

enum AppCoordinatorTests {
    private static func check(_ condition: Bool, _ message: String) {
        if !condition {
            fputs("FAIL [AppCoordinatorTests]: \(message)\n", stderr)
            exit(1)
        }
    }

    static func runAll() {
        testLifecycleStateMachineTransitions()
        testScreenTemplatePresets()
        testProfileMutationsOnCoordinator()
        print(
            "[PASS] AppCoordinatorTests (lifecycle state machine, screen templates, profile CRUD mutations)"
        )
    }

    private static func testLifecycleStateMachineTransitions() {
        var sm = AppLifecycleStateMachine()
        check(sm.state == .idle, "initial state is idle")

        // Invalid transitions from idle rejected.
        check(!sm.transition(on: .enterArrange), "cannot enter arrange from idle")
        check(!sm.transition(on: .finishRestore), "cannot finish restore from idle")
        check(sm.state == .idle, "state unchanged after invalid transitions")

        // Full lifecycle: idle -> starting -> running <-> arranging -> restoring -> idle.
        check(sm.transition(on: .beginStart) && sm.state == .starting, "idle -> starting")
        check(sm.transition(on: .startSucceeded) && sm.state == .running, "starting -> running")
        check(sm.transition(on: .enterArrange) && sm.state == .arranging, "running -> arranging")
        check(sm.transition(on: .exitArrange) && sm.state == .running, "arranging -> running")
        check(sm.transition(on: .enterArrange) && sm.state == .arranging, "re-enter arranging")
        check(sm.transition(on: .beginRestore) && sm.state == .restoring, "arranging -> restoring")
        check(sm.transition(on: .finishRestore) && sm.state == .idle, "restoring -> idle")

        // Start failure path: idle -> starting -> restoring -> idle.
        check(sm.transition(on: .beginStart) && sm.state == .starting, "restart -> starting")
        check(sm.transition(on: .startFailed) && sm.state == .restoring, "starting -> restoring")
        check(sm.transition(on: .finishRestore) && sm.state == .idle, "restoring -> idle")
    }

    private static func testScreenTemplatePresets() {
        let s1080 = ScreenTemplate.standard1080p.makeSpec(id: "t1", existingCount: 0)
        check(s1080.logicalWidth == 1920 && s1080.logicalHeight == 1080, "1080p dimensions")
        check(s1080.curveRadiusM == 0.0 && s1080.hiDPI, "1080p flat HiDPI")

        let s1440 = ScreenTemplate.qhd1440p.makeSpec(id: "t2", existingCount: 1)
        check(s1440.logicalWidth == 2560 && s1440.logicalHeight == 1440, "1440p dimensions")

        let sUltra = ScreenTemplate.ultrawide21x9.makeSpec(id: "t3", existingCount: 0)
        check(sUltra.logicalWidth == 2560 && sUltra.logicalHeight == 1080, "21:9 dimensions")
        check(sUltra.curveRadiusM > 1.0, "21:9 curved by default")

        let sPort = ScreenTemplate.portrait9x16.makeSpec(id: "t4", existingCount: 1)
        check(sPort.logicalWidth == 900 && sPort.logicalHeight == 1600, "9:16 portrait dimensions")
        check(sPort.heightM > sPort.widthM, "portrait height > width")
    }

    private static func testProfileMutationsOnCoordinator() {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("svd_coord_test_\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        MainActor.assumeIsolated {
            let store = ProfileStore(directoryURL: tempDir)
            let coordinator = AppCoordinator(profileStore: store)
            check(coordinator.state == .idle, "coordinator starts idle")
            check(coordinator.profiles.count == 3, "seeded 3 default profiles")

            do {
                try coordinator.createProfile(named: "work_focus")
                check(coordinator.activeProfile.name == "work_focus", "created & activated profile")
                check(coordinator.profiles.count == 4, "profile count is 4")

                try coordinator.duplicateProfile(named: "work_focus", as: "work_focus_v2")
                check(
                    coordinator.activeProfile.name == "work_focus_v2",
                    "duplicated & activated profile"
                )
                check(coordinator.profiles.count == 5, "profile count is 5")

                try coordinator.renameProfile(from: "work_focus_v2", to: "work_renamed")
                check(coordinator.activeProfile.name == "work_renamed", "renamed active profile")
                check(coordinator.profiles.count == 5, "profile count preserved after rename")

                try coordinator.deleteProfile(named: "work_renamed")
                check(coordinator.profiles.count == 4, "profile count decremented after delete")
                check(
                    coordinator.activeProfile.name != "work_renamed",
                    "active profile switched after deleting active"
                )
            } catch {
                check(false, "coordinator profile mutation threw unexpectedly: \(error)")
            }
        }
    }
}
