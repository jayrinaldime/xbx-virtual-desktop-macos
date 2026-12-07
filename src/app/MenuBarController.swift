import AppKit
import Combine
import Foundation
import SwiftUI

/// Layer 4 macOS Menu Bar controller (`NSStatusItem`) + Workspace Editor window host.
@MainActor
public final class MenuBarController: NSObject {
    private let coordinator: AppCoordinator
    private let statusItem: NSStatusItem
    private let menu = NSMenu()
    private var editorWindow: NSWindow?
    private var cancellables: Set<AnyCancellable> = []

    public init(coordinator: AppCoordinator) {
        self.coordinator = coordinator
        self.statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        super.init()

        if let button = statusItem.button {
            button.image = NSImage(
                systemSymbolName: "eyeglasses",
                accessibilityDescription: "Spatial Virtual Desktop"
            )
            button.toolTip = "Spatial Virtual Desktop"
        }
        statusItem.menu = menu

        coordinator.objectWillChange
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in
                Task { @MainActor [weak self] in
                    self?.rebuildMenu()
                }
            }
            .store(in: &cancellables)

        rebuildMenu()
    }

    public func openProfileEditor() {
        if let existing = editorWindow {
            existing.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
            return
        }

        let rootView = ProfileEditorView(coordinator: coordinator)
        let hostingController = NSHostingController(rootView: rootView)
        let window = NSWindow(contentViewController: hostingController)
        window.title = "Spatial Virtual Desktop — Workspace Editor"
        window.setContentSize(NSSize(width: 820, height: 560))
        window.styleMask = [.titled, .closable, .miniaturizable, .resizable]
        window.center()
        window.isReleasedWhenClosed = false
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        editorWindow = window
    }

    private func rebuildMenu() {
        menu.removeAllItems()

        let statusTitle: String
        if coordinator.state == .running || coordinator.state == .arranging {
            let hzStr = String(format: "%.0f Hz", coordinator.xrealHz)
            statusTitle = "Status: \(coordinator.statusMessage) • XREAL \(hzStr)"
        } else {
            statusTitle = "Status: \(coordinator.statusMessage)"
        }
        let statusItemEntry = NSMenuItem(title: statusTitle, action: nil, keyEquivalent: "")
        statusItemEntry.isEnabled = false
        menu.addItem(statusItemEntry)

        if let err = coordinator.lastError {
            let errItem = NSMenuItem(title: "Error: \(err)", action: nil, keyEquivalent: "")
            errItem.isEnabled = false
            menu.addItem(errItem)
        }

        menu.addItem(.separator())

        let isRunning = coordinator.state == .running || coordinator.state == .arranging
        let toggleTitle = isRunning ? "Stop Virtual Desktop" : "Start Virtual Desktop"
        let toggleItem = NSMenuItem(
            title: toggleTitle,
            action: #selector(handleStartStop),
            keyEquivalent: ""
        )
        toggleItem.target = self
        menu.addItem(toggleItem)

        let recenterItem = NSMenuItem(
            title: "Recenter Workspace",
            action: #selector(handleRecenter),
            keyEquivalent: "r"
        )
        recenterItem.keyEquivalentModifierMask = [.command, .option]
        recenterItem.target = self
        recenterItem.isEnabled = isRunning
        menu.addItem(recenterItem)

        let arrangeTitle =
            coordinator.state == .arranging ? "Exit Arrange Mode" : "Enter Arrange Mode"
        let arrangeItem = NSMenuItem(
            title: arrangeTitle,
            action: #selector(handleToggleArrange),
            keyEquivalent: "g"
        )
        arrangeItem.keyEquivalentModifierMask = [.command, .option]
        arrangeItem.target = self
        arrangeItem.isEnabled = isRunning
        menu.addItem(arrangeItem)

        let warpItem = NSMenuItem(
            title: "Warp Cursor to Gaze",
            action: #selector(handleWarpCursor),
            keyEquivalent: "w"
        )
        warpItem.keyEquivalentModifierMask = [.command, .option]
        warpItem.target = self
        warpItem.isEnabled = isRunning
        menu.addItem(warpItem)

        menu.addItem(.separator())

        // Profiles submenu.
        let profilesMenu = NSMenu()
        for profile in coordinator.profiles {
            let item = NSMenuItem(
                title: profile.name,
                action: #selector(handleSelectProfile(_:)),
                keyEquivalent: ""
            )
            item.target = self
            item.representedObject = profile.name
            item.state = profile.name == coordinator.activeProfile.name ? .on : .off
            profilesMenu.addItem(item)
        }
        let profilesRoot = NSMenuItem(title: "Workspace Profile", action: nil, keyEquivalent: "")
        profilesRoot.submenu = profilesMenu
        menu.addItem(profilesRoot)

        // Display Mode submenu.
        let displayModeMenu = NSMenu()
        let mixedItem = NSMenuItem(
            title: "Mixed (Physical + Virtual)",
            action: #selector(handleDisplayModeMixed),
            keyEquivalent: ""
        )
        mixedItem.target = self
        mixedItem.state = coordinator.activeProfile.displayMode == .mixed ? .on : .off
        displayModeMenu.addItem(mixedItem)

        let virtualOnlyItem = NSMenuItem(
            title: "Virtual-Only",
            action: #selector(handleDisplayModeVirtualOnly),
            keyEquivalent: ""
        )
        virtualOnlyItem.target = self
        virtualOnlyItem.state = coordinator.activeProfile.displayMode == .virtualOnly ? .on : .off
        displayModeMenu.addItem(virtualOnlyItem)

        let displayModeRoot = NSMenuItem(title: "Display Mode", action: nil, keyEquivalent: "")
        displayModeRoot.submenu = displayModeMenu
        menu.addItem(displayModeRoot)

        // Tracking Mode submenu.
        let trackingMenu = NSMenu()
        let threeDoFItem = NSMenuItem(
            title: "3DoF (XREAL IMU)",
            action: #selector(handleTracking3DoF),
            keyEquivalent: ""
        )
        threeDoFItem.target = self
        threeDoFItem.state = coordinator.activeProfile.trackingMode == .threeDoF ? .on : .off
        trackingMenu.addItem(threeDoFItem)

        let hybridItem = NSMenuItem(
            title: "Hybrid 6DoF (TrackIR 5 + XREAL)",
            action: #selector(handleTrackingHybrid),
            keyEquivalent: ""
        )
        hybridItem.target = self
        hybridItem.state = coordinator.activeProfile.trackingMode == .hybridSixDoF ? .on : .off
        trackingMenu.addItem(hybridItem)

        let trackingRoot = NSMenuItem(title: "Tracking Mode", action: nil, keyEquivalent: "")
        trackingRoot.submenu = trackingMenu
        menu.addItem(trackingRoot)

        menu.addItem(.separator())

        // Permission & Separate Spaces warnings with System Settings deep links.
        if !coordinator.hasScreenRecording {
            let item = NSMenuItem(
                title: "Warning: Enable Screen Recording...",
                action: #selector(openScreenRecordingSettings),
                keyEquivalent: ""
            )
            item.target = self
            menu.addItem(item)
        }
        if !coordinator.hasAccessibility {
            let item = NSMenuItem(
                title: "Info: Enable Accessibility for Mouse Guard...",
                action: #selector(openAccessibilitySettings),
                keyEquivalent: ""
            )
            item.target = self
            menu.addItem(item)
        }
        if !coordinator.hasSeparateSpaces {
            let item = NSMenuItem(
                title: "Warning: Enable 'Displays have separate Spaces'...",
                action: #selector(openDesktopDockSettings),
                keyEquivalent: ""
            )
            item.target = self
            menu.addItem(item)
        }

        let editorItem = NSMenuItem(
            title: "Open Workspace Editor...",
            action: #selector(handleOpenEditor),
            keyEquivalent: ","
        )
        editorItem.target = self
        menu.addItem(editorItem)

        let restoreItem = NSMenuItem(
            title: "Emergency Restore",
            action: #selector(handleEmergencyRestore),
            keyEquivalent: ""
        )
        restoreItem.target = self
        menu.addItem(restoreItem)

        menu.addItem(.separator())

        let quitItem = NSMenuItem(
            title: "Quit Spatial Virtual Desktop",
            action: #selector(handleQuit),
            keyEquivalent: "q"
        )
        quitItem.target = self
        menu.addItem(quitItem)
    }

    @objc private func handleStartStop() {
        let isRunning = coordinator.state == .running || coordinator.state == .arranging
        Task {
            if isRunning {
                await coordinator.stopVirtualDesktop()
            } else {
                await coordinator.startVirtualDesktop()
            }
        }
    }

    @objc private func handleRecenter() {
        coordinator.recenterWorkspace()
    }

    @objc private func handleToggleArrange() {
        coordinator.toggleArrangeMode()
    }

    @objc private func handleWarpCursor() {
        coordinator.warpCursorToGaze()
    }

    @objc private func handleSelectProfile(_ sender: NSMenuItem) {
        guard let name = sender.representedObject as? String else { return }
        Task { await coordinator.switchProfile(named: name) }
    }

    @objc private func handleDisplayModeMixed() {
        Task { await coordinator.setDisplayMode(.mixed) }
    }

    @objc private func handleDisplayModeVirtualOnly() {
        Task { await coordinator.setDisplayMode(.virtualOnly) }
    }

    @objc private func handleTracking3DoF() {
        coordinator.setTrackingMode(.threeDoF)
    }

    @objc private func handleTrackingHybrid() {
        coordinator.setTrackingMode(.hybridSixDoF)
    }

    @objc private func handleOpenEditor() {
        openProfileEditor()
    }

    @objc private func handleEmergencyRestore() {
        coordinator.emergencyRestore()
    }

    @objc private func handleQuit() {
        coordinator.emergencyRestore()
        NSApp.terminate(nil)
    }

    @objc private func openScreenRecordingSettings() {
        CaptureManager.requestScreenRecordingPermission()
        if let url = URL(
            string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture"
        ) {
            NSWorkspace.shared.open(url)
        }
    }

    @objc private func openAccessibilitySettings() {
        MouseRouter.requestAccessibilityPermission()
        if let url = URL(
            string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility"
        ) {
            NSWorkspace.shared.open(url)
        }
    }

    @objc private func openDesktopDockSettings() {
        if let url = URL(
            string: "x-apple.systempreferences:com.apple.Desktop-Settings.extension"
        ) {
            NSWorkspace.shared.open(url)
        }
    }
}
