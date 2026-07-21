import Carbon.HIToolbox
import Foundation

public enum GlobalHotKeyError: LocalizedError, Sendable, Equatable {
    case eventHandlerInstallationFailed(status: OSStatus)
    case registrationFailed(status: OSStatus)

    public var errorDescription: String? {
        switch self {
        case let .eventHandlerInstallationFailed(status):
            return "The global shortcut event handler could not be installed (OSStatus \(status))."
        case let .registrationFailed(status):
            return "The global shortcut could not be registered (OSStatus \(status))."
        }
    }
}

/// Optional system-wide press/release shortcut for push-to-talk.
///
/// Carbon's registered-hot-key API avoids the Accessibility permission needed
/// by a global NSEvent key monitor. Registration and teardown must run on the
/// main actor because the underlying API is not thread-safe.
@MainActor
public final class GlobalHotKey {
    public nonisolated static let defaultKeyCode = UInt32(kVK_Space)
    public nonisolated static let defaultModifiers = UInt32(controlKey | optionKey)

    public var onPress: (() -> Void)?
    public var onRelease: (() -> Void)?

    public let keyCode: UInt32
    public let modifiers: UInt32

    public private(set) var isRegistered = false

    private let hotKeyID: EventHotKeyID
    private var hotKeyRef: EventHotKeyRef?
    private var eventHandlerRef: EventHandlerRef?
    private var isPressed = false

    public init(
        keyCode: UInt32 = GlobalHotKey.defaultKeyCode,
        modifiers: UInt32 = GlobalHotKey.defaultModifiers,
        identifier: UInt32 = 1,
        onPress: (() -> Void)? = nil,
        onRelease: (() -> Void)? = nil
    ) {
        self.keyCode = keyCode
        self.modifiers = modifiers
        self.hotKeyID = EventHotKeyID(
            signature: Self.signature,
            id: identifier
        )
        self.onPress = onPress
        self.onRelease = onRelease
    }

    deinit {
        if let hotKeyRef {
            UnregisterEventHotKey(hotKeyRef)
        }
        if let eventHandlerRef {
            RemoveEventHandler(eventHandlerRef)
        }
    }

    public func register() throws {
        guard !isRegistered else { return }

        var eventTypes = [
            EventTypeSpec(
                eventClass: OSType(kEventClassKeyboard),
                eventKind: UInt32(kEventHotKeyPressed)
            ),
            EventTypeSpec(
                eventClass: OSType(kEventClassKeyboard),
                eventKind: UInt32(kEventHotKeyReleased)
            )
        ]

        let userData = Unmanaged.passUnretained(self).toOpaque()
        let handlerStatus = eventTypes.withUnsafeMutableBufferPointer { types in
            InstallEventHandler(
                GetApplicationEventTarget(),
                Self.eventHandler,
                types.count,
                types.baseAddress,
                userData,
                &eventHandlerRef
            )
        }
        guard handlerStatus == noErr else {
            eventHandlerRef = nil
            throw GlobalHotKeyError.eventHandlerInstallationFailed(
                status: handlerStatus
            )
        }

        let registrationStatus = RegisterEventHotKey(
            keyCode,
            modifiers,
            hotKeyID,
            GetApplicationEventTarget(),
            0,
            &hotKeyRef
        )
        guard registrationStatus == noErr else {
            if let eventHandlerRef {
                RemoveEventHandler(eventHandlerRef)
                self.eventHandlerRef = nil
            }
            hotKeyRef = nil
            throw GlobalHotKeyError.registrationFailed(
                status: registrationStatus
            )
        }

        isRegistered = true
    }

    public func unregister() {
        if let hotKeyRef {
            UnregisterEventHotKey(hotKeyRef)
            self.hotKeyRef = nil
        }
        if let eventHandlerRef {
            RemoveEventHandler(eventHandlerRef)
            self.eventHandlerRef = nil
        }
        isPressed = false
        isRegistered = false
    }

    private func handle(event: EventRef) -> OSStatus {
        var receivedID = EventHotKeyID()
        let parameterStatus = GetEventParameter(
            event,
            EventParamName(kEventParamDirectObject),
            EventParamType(typeEventHotKeyID),
            nil,
            MemoryLayout<EventHotKeyID>.size,
            nil,
            &receivedID
        )
        guard parameterStatus == noErr else { return parameterStatus }
        guard receivedID.signature == hotKeyID.signature,
              receivedID.id == hotKeyID.id else {
            return OSStatus(eventNotHandledErr)
        }

        switch GetEventKind(event) {
        case UInt32(kEventHotKeyPressed):
            guard !isPressed else { return noErr }
            isPressed = true
            onPress?()
            return noErr
        case UInt32(kEventHotKeyReleased):
            guard isPressed else { return noErr }
            isPressed = false
            onRelease?()
            return noErr
        default:
            return OSStatus(eventNotHandledErr)
        }
    }

    private static let signature: OSType = 0x4344_5856 // "CDXV"

    private nonisolated static let eventHandler: EventHandlerUPP = {
        _, event, userData in
        guard let event, let userData else {
            return OSStatus(eventNotHandledErr)
        }

        let hotKey = Unmanaged<GlobalHotKey>
            .fromOpaque(userData)
            .takeUnretainedValue()

        // Registered hot-key events are delivered to the main application
        // event target. Hop explicitly so actor isolation remains clear.
        var status = OSStatus(eventNotHandledErr)
        MainActor.assumeIsolated {
            status = hotKey.handle(event: event)
        }
        return status
    }
}
