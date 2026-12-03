import Carbon.HIToolbox
import Foundation

/// Global hotkey via Carbon RegisterEventHotKey — no Accessibility permission needed.
final class HotKey {
    var onPress: (() -> Void)?

    /// False when RegisterEventHotKey failed (e.g. another app owns this shortcut) — caller must surface this.
    private(set) var isRegistered: Bool

    private var hotKeyRef: EventHotKeyRef?
    private var eventHandlerRef: EventHandlerRef?
    private let hotKeyID = EventHotKeyID(signature: OSType(0x4748_4B31), id: 1) // 'GHK1'

    init(keyCode: UInt32 = UInt32(kVK_ANSI_R), modifiers: UInt32 = UInt32(controlKey | optionKey)) {
        isRegistered = false
        var eventType = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        let selfPtr = Unmanaged.passUnretained(self).toOpaque()
        InstallEventHandler(GetApplicationEventTarget(), { _, event, userData in
            guard let event, let userData else { return noErr }
            var pressedID = EventHotKeyID()
            // A failed extraction leaves pressedID undefined garbage; fail closed and drop the press.
            guard GetEventParameter(event, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID),
                                     nil, MemoryLayout<EventHotKeyID>.size, nil, &pressedID) == noErr else { return noErr }
            let hotKey = Unmanaged<HotKey>.fromOpaque(userData).takeUnretainedValue()
            if pressedID.id == hotKey.hotKeyID.id {
                DispatchQueue.main.async { hotKey.onPress?() }
            }
            return noErr
        }, 1, &eventType, selfPtr, &eventHandlerRef)
        let status = RegisterEventHotKey(keyCode, modifiers, hotKeyID, GetApplicationEventTarget(), 0, &hotKeyRef)
        isRegistered = status == noErr
    }

    deinit {
        if let hotKeyRef { UnregisterEventHotKey(hotKeyRef) }
        if let eventHandlerRef { RemoveEventHandler(eventHandlerRef) }
    }
}
