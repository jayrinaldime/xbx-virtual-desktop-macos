import Carbon.HIToolbox
import Foundation

public enum GlobalHotKeyAction: Equatable, Sendable {
    case emergencyRestore
    case warpCursorToGaze
    case toggleArrangeMode
    case recenterWorkspace
}

/// Registers global macOS Carbon hotkeys that work from ANY screen/app without needing
/// Accessibility permission:
///   - Key "0" (top-row ANSI 0 and Numpad 0) -> immediate emergency exit/restore
///   - Cmd+Opt+Ctrl+Esc -> immediate emergency exit/restore
///   - Cmd+Opt+W -> Head-Gaze Cursor Warp (when action handler is supplied)
///   - Cmd+Opt+G -> Toggle Arrange Mode
///   - Cmd+Opt+R -> Recenter Workspace Anchor
public final class EmergencyHotKeyMonitor {
    private static let signature: OSType = 0x5356_4445  // 'SVDE'

    private var eventHandlerRef: EventHandlerRef?
    private var hotKeyRefs: [EventHotKeyRef] = []
    private let onAction: (GlobalHotKeyAction) -> Void
    private let registerExtendedActions: Bool

    public convenience init(onTrigger: @escaping () -> Void) {
        self.init(registerExtendedActions: false) { action in
            if action == .emergencyRestore {
                onTrigger()
            }
        }
    }

    public init(
        registerExtendedActions: Bool = true,
        onAction: @escaping (GlobalHotKeyAction) -> Void
    ) {
        self.registerExtendedActions = registerExtendedActions
        self.onAction = onAction
    }

    deinit {
        stop()
    }

    @discardableResult
    public func start() -> Bool {
        stop()

        var eventSpec = EventTypeSpec(
            eventClass: OSType(kEventClassKeyboard),
            eventKind: UInt32(kEventHotKeyPressed)
        )

        let selfPtr = Unmanaged.passUnretained(self).toOpaque()
        let status = InstallEventHandler(
            GetApplicationEventTarget(),
            { _, eventRef, userData in
                guard let userData else { return noErr }
                let monitor = Unmanaged<EmergencyHotKeyMonitor>.fromOpaque(userData)
                    .takeUnretainedValue()
                var hotKeyID = EventHotKeyID()
                if let eventRef {
                    let err = GetEventParameter(
                        eventRef,
                        EventParamName(kEventParamDirectObject),
                        EventParamType(typeEventHotKeyID),
                        nil,
                        MemoryLayout<EventHotKeyID>.size,
                        nil,
                        &hotKeyID
                    )
                    if err == noErr {
                        monitor.dispatchHotKeyID(hotKeyID.id)
                        return noErr
                    }
                }
                monitor.onAction(.emergencyRestore)
                return noErr
            },
            1,
            &eventSpec,
            selfPtr,
            &eventHandlerRef
        )
        guard status == noErr else {
            return false
        }

        var bindings: [(keyCode: UInt32, modifiers: UInt32, id: UInt32)] = [
            (UInt32(kVK_ANSI_0), 0, 1),
            (UInt32(kVK_ANSI_Keypad0), 0, 2),
            (UInt32(kVK_Escape), UInt32(cmdKey | optionKey | controlKey), 3),
        ]
        if registerExtendedActions {
            let cmdOpt = UInt32(cmdKey | optionKey)
            bindings.append((UInt32(kVK_ANSI_W), cmdOpt, 4))
            bindings.append((UInt32(kVK_ANSI_G), cmdOpt, 5))
            bindings.append((UInt32(kVK_ANSI_R), cmdOpt, 6))
        }

        var registeredAny = false
        for binding in bindings {
            var hotKeyRef: EventHotKeyRef?
            let hotKeyID = EventHotKeyID(signature: Self.signature, id: binding.id)
            let regStatus = RegisterEventHotKey(
                binding.keyCode,
                binding.modifiers,
                hotKeyID,
                GetApplicationEventTarget(),
                0,
                &hotKeyRef
            )
            if regStatus == noErr, let ref = hotKeyRef {
                hotKeyRefs.append(ref)
                registeredAny = true
            }
        }
        return registeredAny
    }

    public func stop() {
        for ref in hotKeyRefs {
            UnregisterEventHotKey(ref)
        }
        hotKeyRefs.removeAll()
        if let handler = eventHandlerRef {
            RemoveEventHandler(handler)
            eventHandlerRef = nil
        }
    }

    private func dispatchHotKeyID(_ id: UInt32) {
        switch id {
        case 4:
            onAction(.warpCursorToGaze)
        case 5:
            onAction(.toggleArrangeMode)
        case 6:
            onAction(.recenterWorkspace)
        default:
            onAction(.emergencyRestore)
        }
    }
}
