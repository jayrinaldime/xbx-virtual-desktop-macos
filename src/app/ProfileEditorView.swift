import Foundation
import SwiftUI

/// Layer 4 SwiftUI Workspace Profile & Live Virtual Display Editor.
public struct ProfileEditorView: View {
    @ObservedObject private var coordinator: AppCoordinator
    @State private var newProfileName: String = ""
    @State private var renameTargetName: String = ""

    public init(coordinator: AppCoordinator) {
        self.coordinator = coordinator
    }

    public var body: some View {
        HSplitView {
            sidebar
                .frame(minWidth: 230, idealWidth: 250, maxWidth: 290)
            detailPane
                .frame(minWidth: 520)
        }
        .padding(12)
        .onAppear {
            coordinator.refreshEnvironmentStatus()
            renameTargetName = coordinator.activeProfile.name
        }
    }

    private var sidebar: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Workspace Profiles")
                .font(.headline)

            List(coordinator.profiles, id: \.name) { profile in
                HStack {
                    Image(
                        systemName: profile.name == coordinator.activeProfile.name
                            ? "checkmark.circle.fill"
                            : "circle"
                    )
                    .foregroundColor(
                        profile.name == coordinator.activeProfile.name ? .accentColor : .secondary
                    )
                    VStack(alignment: .leading, spacing: 2) {
                        Text(profile.name)
                            .font(.subheadline)
                            .lineLimit(1)
                        Text(
                            "\(profile.displays.count) screen(s) • \(profile.displayMode.rawValue)"
                        )
                        .font(.caption2)
                        .foregroundColor(.secondary)
                    }
                    Spacer()
                }
                .contentShape(Rectangle())
                .onTapGesture {
                    renameTargetName = profile.name
                    Task { await coordinator.switchProfile(named: profile.name) }
                }
            }
            .listStyle(.bordered)

            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    TextField("New profile name", text: $newProfileName)
                        .textFieldStyle(.roundedBorder)
                    Button("New") {
                        let name = newProfileName.trimmingCharacters(in: .whitespacesAndNewlines)
                        guard !name.isEmpty else { return }
                        try? coordinator.createProfile(named: name)
                        newProfileName = ""
                        renameTargetName = coordinator.activeProfile.name
                    }
                }

                HStack {
                    Button("Duplicate") {
                        let copyName = "\(coordinator.activeProfile.name)_copy"
                        try? coordinator.duplicateProfile(
                            named: coordinator.activeProfile.name,
                            as: copyName
                        )
                        renameTargetName = coordinator.activeProfile.name
                    }
                    Button("Delete") {
                        try? coordinator.deleteProfile(named: coordinator.activeProfile.name)
                        renameTargetName = coordinator.activeProfile.name
                    }
                    .disabled(coordinator.profiles.count <= 1)
                }

                HStack {
                    TextField("Rename active", text: $renameTargetName)
                        .textFieldStyle(.roundedBorder)
                    Button("Rename") {
                        let trimmed = renameTargetName.trimmingCharacters(
                            in: .whitespacesAndNewlines
                        )
                        guard !trimmed.isEmpty, trimmed != coordinator.activeProfile.name else {
                            return
                        }
                        try? coordinator.renameProfile(
                            from: coordinator.activeProfile.name,
                            to: trimmed
                        )
                    }
                }
            }

            Divider()

            VStack(alignment: .leading, spacing: 4) {
                Text("System Status")
                    .font(.caption)
                    .foregroundColor(.secondary)
                statusBadge(
                    label: "Screen Recording",
                    ok: coordinator.hasScreenRecording
                )
                statusBadge(
                    label: "Accessibility (Mouse Guard)",
                    ok: coordinator.hasAccessibility
                )
                statusBadge(
                    label: "Separate Spaces",
                    ok: coordinator.hasSeparateSpaces
                )
                statusBadge(
                    label: String(format: "XREAL IMU (%.0f Hz)", coordinator.xrealHz),
                    ok: coordinator.xrealConnected
                )
            }
        }
    }

    private var detailPane: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text(coordinator.activeProfile.name)
                        .font(.title3)
                        .bold()
                    Text("State: \(coordinator.state.rawValue) • \(coordinator.statusMessage)")
                        .font(.caption)
                        .foregroundColor(.secondary)
                }
                Spacer()
                Button(
                    coordinator.state == .running || coordinator.state == .arranging
                        ? "Stop" : "Start"
                ) {
                    let running =
                        coordinator.state == .running || coordinator.state == .arranging
                    Task {
                        if running {
                            await coordinator.stopVirtualDesktop()
                        } else {
                            await coordinator.startVirtualDesktop()
                        }
                    }
                }
                .buttonStyle(.borderedProminent)
            }

            HStack(spacing: 16) {
                Picker(
                    "Display Mode",
                    selection: Binding(
                        get: { coordinator.activeProfile.displayMode },
                        set: { mode in Task { await coordinator.setDisplayMode(mode) } }
                    )
                ) {
                    Text("Mixed").tag(DisplayMode.mixed)
                    Text("Virtual-Only").tag(DisplayMode.virtualOnly)
                }
                .pickerStyle(.segmented)

                Picker(
                    "Tracking",
                    selection: Binding(
                        get: { coordinator.activeProfile.trackingMode },
                        set: { mode in coordinator.setTrackingMode(mode) }
                    )
                ) {
                    Text("3DoF XREAL").tag(TrackingMode.threeDoF)
                    Text("Hybrid 6DoF").tag(TrackingMode.hybridSixDoF)
                }
                .pickerStyle(.segmented)
            }

            HStack {
                Text("Add Monitor:")
                    .font(.caption)
                    .foregroundColor(.secondary)
                ForEach(ScreenTemplate.allCases) { template in
                    Button(template.rawValue) {
                        Task { await coordinator.addVirtualScreen(template: template) }
                    }
                    .controlSize(.small)
                }
            }

            Divider()

            ScrollView {
                VStack(spacing: 12) {
                    ForEach(coordinator.activeProfile.displays) { spec in
                        ScreenSpecEditorCard(
                            spec: spec,
                            onChange: { updated in
                                Task { await coordinator.updateScreenSpec(updated) }
                            },
                            onPlaceAtGaze: {
                                coordinator.placeScreenAtCurrentGaze(specID: spec.id)
                            },
                            onDelete: {
                                Task { await coordinator.removeVirtualScreen(specID: spec.id) }
                            }
                        )
                    }
                }
            }
        }
    }

    private func statusBadge(label: String, ok: Bool) -> some View {
        HStack(spacing: 6) {
            Circle()
                .fill(ok ? Color.green : Color.orange)
                .frame(width: 8, height: 8)
            Text(label)
                .font(.caption)
        }
    }
}

private struct ScreenSpecEditorCard: View {
    let spec: VirtualScreenSpec
    let onChange: (VirtualScreenSpec) -> Void
    let onPlaceAtGaze: () -> Void
    let onDelete: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text(
                    "\(spec.label) (\(spec.logicalWidth)×\(spec.logicalHeight)\(spec.hiDPI ? " HiDPI" : ""))"
                )
                .font(.headline)
                Spacer()
                Button("Place Where I'm Looking") {
                    onPlaceAtGaze()
                }
                .controlSize(.small)
                Button("Delete", role: .destructive) {
                    onDelete()
                }
                .controlSize(.small)
            }

            sliderRow(
                title: "Distance (m)",
                value: Binding(
                    get: { Double(abs(spec.anchorPositionSIMD.z)) },
                    set: { newVal in
                        var copy = spec
                        var pos = copy.anchorPositionSIMD
                        pos.z = -Float(newVal)
                        copy.anchorPosM = [pos.x, pos.y, pos.z]
                        onChange(copy)
                    }
                ),
                range: 0.6...4.5
            )

            sliderRow(
                title: "Height Y (m)",
                value: Binding(
                    get: { Double(spec.anchorPositionSIMD.y) },
                    set: { newVal in
                        var copy = spec
                        var pos = copy.anchorPositionSIMD
                        pos.y = Float(newVal)
                        copy.anchorPosM = [pos.x, pos.y, pos.z]
                        onChange(copy)
                    }
                ),
                range: -0.6...1.0
            )

            sliderRow(
                title: "Yaw (°)",
                value: Binding(
                    get: { Double(spec.anchorEulerDegSIMD.x) },
                    set: { newVal in
                        var copy = spec
                        var euler = copy.anchorEulerDegSIMD
                        euler.x = Float(newVal)
                        copy.anchorEulerDeg = [euler.x, euler.y, euler.z]
                        onChange(copy)
                    }
                ),
                range: -75.0...75.0
            )

            sliderRow(
                title: "Pitch (°)",
                value: Binding(
                    get: { Double(spec.anchorEulerDegSIMD.y) },
                    set: { newVal in
                        var copy = spec
                        var euler = copy.anchorEulerDegSIMD
                        euler.y = Float(newVal)
                        copy.anchorEulerDeg = [euler.x, euler.y, euler.z]
                        onChange(copy)
                    }
                ),
                range: -35.0...35.0
            )

            sliderRow(
                title: "Width (m)",
                value: Binding(
                    get: { Double(spec.widthM) },
                    set: { newVal in
                        var copy = spec
                        copy.widthM = Float(newVal)
                        onChange(copy)
                    }
                ),
                range: 0.4...3.2
            )

            sliderRow(
                title: "Curve R (m, 0=Flat)",
                value: Binding(
                    get: { Double(spec.curveRadiusM) },
                    set: { newVal in
                        var copy = spec
                        copy.curveRadiusM = newVal < 0.75 ? 0.0 : Float(newVal)
                        onChange(copy)
                    }
                ),
                range: 0.0...5.0
            )

            HStack(spacing: 16) {
                Toggle(
                    "Auto-Face User",
                    isOn: Binding(
                        get: { spec.autoFaceUser },
                        set: { val in
                            var copy = spec
                            copy.autoFaceUser = val
                            onChange(copy)
                        }
                    )
                )
                Toggle(
                    "Anchor Locked",
                    isOn: Binding(
                        get: { spec.anchorLocked },
                        set: { val in
                            var copy = spec
                            copy.anchorLocked = val
                            onChange(copy)
                        }
                    )
                )
            }
        }
        .padding(10)
        .background(Color(nsColor: .controlBackgroundColor))
        .cornerRadius(8)
    }

    private func sliderRow(
        title: String,
        value: Binding<Double>,
        range: ClosedRange<Double>
    ) -> some View {
        HStack {
            Text(title)
                .font(.caption)
                .frame(width: 130, alignment: .leading)
            Slider(value: value, in: range)
            Text(String(format: "%.2f", value.wrappedValue))
                .font(.caption.monospacedDigit())
                .frame(width: 48, alignment: .trailing)
        }
    }
}
