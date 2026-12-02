import AppKit
import ApplicationServices
import Carbon.HIToolbox
import ServiceManagement

/// One result from the system-wide dictation hotkey.
struct DictationEvent: Identifiable {
    enum Outcome: Equatable {
        case typed
        case copied
        case rejected(String)
    }

    let id = UUID()
    let date = Date()
    let prediction: Prediction
    let outcome: Outcome
    /// The motion, kept in memory so the user can confirm or correct this result.
    var capture: DictationCapture? = nil
    var learnedPhrase: String? = nil
    var learnedTakeID: UUID? = nil
    var canLearn: Bool { capture != nil && learnedTakeID == nil }

    var summary: String {
        switch outcome {
        case .typed: return "Typed “\(prediction.text)”"
        case .copied: return "Copied “\(prediction.text)” · allow Accessibility to type it"
        case let .rejected(reason): return reason
        }
    }
}

struct DictationCapture {
    let samples: [MotionSample]
    let startedAt: Date
    let startedAtUptime: Double
    let stoppedAtUptime: Double
}

/// A system-wide hold-to-talk shortcut. Carbon hot keys work while another app is frontmost and
/// need no Accessibility permission.
final class HotKey {
    static let shortcutTitle = "⌃⌥D"
    private static let keyCode = UInt32(kVK_ANSI_D)
    private static let modifiers = UInt32(controlKey | optionKey)
    private static let signature: OSType = 0x5344_484B // "SDHK"

    private var hotKeyRef: EventHotKeyRef?
    private var handlerRef: EventHandlerRef?
    private var isHeld = false
    private let onPress: () -> Void
    private let onRelease: () -> Void

    init(onPress: @escaping () -> Void, onRelease: @escaping () -> Void) {
        self.onPress = onPress
        self.onRelease = onRelease
    }

    var isRegistered: Bool { hotKeyRef != nil }

    func register() throws {
        guard hotKeyRef == nil else { return }
        if handlerRef == nil {
            var specs = [
                EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed)),
                EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyReleased))
            ]
            let status = InstallEventHandler(GetApplicationEventTarget(), { _, event, userData in
                guard let event, let userData else { return OSStatus(eventNotHandledErr) }
                return Unmanaged<HotKey>.fromOpaque(userData).takeUnretainedValue().handle(event)
            }, 2, &specs, Unmanaged.passUnretained(self).toOpaque(), &handlerRef)
            guard status == noErr else {
                throw PrototypeError.message("Could not listen for \(Self.shortcutTitle) (error \(status)).")
            }
        }
        let id = EventHotKeyID(signature: Self.signature, id: 1)
        let status = RegisterEventHotKey(Self.keyCode, Self.modifiers, id, GetApplicationEventTarget(), 0, &hotKeyRef)
        guard status == noErr else {
            hotKeyRef = nil
            throw PrototypeError.message(
                "\(Self.shortcutTitle) is already used by another app (error \(status)). Quit it or free the shortcut.")
        }
    }

    func unregister() {
        if let hotKeyRef { UnregisterEventHotKey(hotKeyRef) }
        hotKeyRef = nil
        if isHeld { isHeld = false; onRelease() }
    }

    private func handle(_ event: EventRef) -> OSStatus {
        var id = EventHotKeyID()
        let status = GetEventParameter(event, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID),
                                       nil, MemoryLayout<EventHotKeyID>.size, nil, &id)
        guard status == noErr, id.signature == Self.signature else { return OSStatus(eventNotHandledErr) }
        switch GetEventKind(event) {
        case UInt32(kEventHotKeyPressed):
            // Ignore key repeat while the shortcut stays down.
            if !isHeld { isHeld = true; onPress() }
        case UInt32(kEventHotKeyReleased):
            if isHeld { isHeld = false; onRelease() }
        default:
            return OSStatus(eventNotHandledErr)
        }
        return noErr
    }

    deinit {
        if let hotKeyRef { UnregisterEventHotKey(hotKeyRef) }
        if let handlerRef { RemoveEventHandler(handlerRef) }
    }
}

/// Puts recognized text into the frontmost app.
enum TextOutput {
    /// Posting keyboard events to other apps needs Accessibility permission.
    static var canType: Bool { AXIsProcessTrusted() }

    static func requestAccess() {
        let prompt = kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String
        _ = AXIsProcessTrustedWithOptions([prompt: true] as CFDictionary)
    }

    static func openAccessibilitySettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") {
            NSWorkspace.shared.open(url)
        }
    }

    /// Types `text` as Unicode key events, or copies it to the clipboard when typing isn't allowed.
    static func insert(_ text: String) -> DictationEvent.Outcome {
        guard canType, let source = CGEventSource(stateID: .hidSystemState) else {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(text, forType: .string)
            return .copied
        }
        for character in text {
            let units = Array(String(character).utf16)
            for keyDown in [true, false] {
                guard let event = CGEvent(keyboardEventSource: source, virtualKey: 0, keyDown: keyDown) else { continue }
                // The hotkey's modifiers may still be held; don't let them turn text into shortcuts.
                event.flags = []
                units.withUnsafeBufferPointer {
                    event.keyboardSetUnicodeString(stringLength: units.count, unicodeString: $0.baseAddress)
                }
                event.post(tap: .cghidEventTap)
            }
        }
        return .typed
    }
}

enum Feedback {
    static func started() { NSSound(named: "Tink")?.play() }
    static func accepted() { NSSound(named: "Pop")?.play() }
    static func rejected() { NSSound(named: "Basso")?.play() }
}

enum LoginItem {
    static var isEnabled: Bool { SMAppService.mainApp.status == .enabled }

    static func set(_ enabled: Bool) throws {
        if enabled { try SMAppService.mainApp.register() }
        else { try SMAppService.mainApp.unregister() }
    }
}
