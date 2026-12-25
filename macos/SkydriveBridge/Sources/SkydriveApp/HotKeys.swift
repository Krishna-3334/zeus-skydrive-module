import AppKit
import Carbon.HIToolbox

/// System-wide hotkeys via Carbon `RegisterEventHotKey`. Needs no Accessibility or Input Monitoring permission.
///
/// - Shift+Space: show or hide the control bar (always registered, if macOS lets us).
/// - Control+Shift+Space: tap to speak, tap again to finish.
/// - Esc: registered ONLY while a session exists, so Esc keeps working normally in other apps otherwise.
///   While registered, a single Esc is consumed by Skydrive; two within 1 s trigger the emergency stop.
@MainActor
final class HotKeyCenter {
    var onToggleBar: (() -> Void)?
    var onSpeak: (() -> Void)?
    private var speakRef: EventHotKeyRef?
    private var speakHeld = false
    private(set) var speakRegistered = false
    var onEscape: (() -> Void)?
    private(set) var toggleRegistered = false
    private(set) var escapeArmed = false
    private var handler: EventHandlerRef?
    private var toggleRef: EventHotKeyRef?
    private var escRef: EventHotKeyRef?
    private static let signature: OSType = 0x534B_4452 // "SKDR"

    init() {
        var specs = [kEventHotKeyPressed, kEventHotKeyReleased].map {
            EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32($0))
        }
        let me = Unmanaged.passUnretained(self).toOpaque()
        InstallEventHandler(GetApplicationEventTarget(), { _, event, userData in
            guard let event, let userData else { return OSStatus(eventNotHandledErr) }
            var hk = EventHotKeyID()
            let st = GetEventParameter(event, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID),
                                       nil, MemoryLayout<EventHotKeyID>.size, nil, &hk)
            guard st == noErr else { return st }
            guard hk.signature == HotKeyCenter.signature else { return OSStatus(eventNotHandledErr) }
            let released = GetEventKind(event) == UInt32(kEventHotKeyReleased)
            let center = Unmanaged<HotKeyCenter>.fromOpaque(userData).takeUnretainedValue()
            MainActor.assumeIsolated { center.fire(hk.id, released: released) } // Carbon delivers hotkeys on the main thread
            return noErr
        }, 2, &specs, me, &handler)
    }

    private func fire(_ id: UInt32, released: Bool) {
        if id == 3 {
            if released { speakHeld = false; return }
            guard !speakHeld else { return }
            speakHeld = true
            onSpeak?()
            return
        }
        guard !released else { return }
        switch id {
        case 1: onToggleBar?()
        case 2: onEscape?()
        default: break
        }
    }

    func registerSpeak() {
        guard speakRef == nil else { return }
        speakRegistered = RegisterEventHotKey(UInt32(kVK_Space), UInt32(controlKey | shiftKey),
            EventHotKeyID(signature: Self.signature, id: 3), GetApplicationEventTarget(), 0, &speakRef) == noErr
    }

    func registerToggle() {
        guard toggleRef == nil else { return }
        let st = RegisterEventHotKey(UInt32(kVK_Space), UInt32(shiftKey), EventHotKeyID(signature: Self.signature, id: 1),
                                     GetApplicationEventTarget(), 0, &toggleRef)
        toggleRegistered = st == noErr
    }

    func setEscapeArmed(_ armed: Bool) {
        guard armed != escapeArmed else { return }
        if armed {
            let st = RegisterEventHotKey(UInt32(kVK_Escape), 0, EventHotKeyID(signature: Self.signature, id: 2),
                                         GetApplicationEventTarget(), 0, &escRef)
            escapeArmed = st == noErr
        } else {
            if let r = escRef { UnregisterEventHotKey(r) }
            escRef = nil; escapeArmed = false
        }
    }

    func unregisterAll() {
        setEscapeArmed(false)
        if let r = speakRef { UnregisterEventHotKey(r) }
        speakRef = nil
        speakRegistered = false
        speakHeld = false
        if let r = toggleRef { UnregisterEventHotKey(r) }
        toggleRef = nil; toggleRegistered = false
    }
}
