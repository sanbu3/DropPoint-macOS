import AppKit
import CoreGraphics
import Carbon.HIToolbox
import IOKit.hidsystem

/// Detects both sides of the same modifier using local or global flags events.
@MainActor
final class ModifierPairMonitor {
    var onTrigger: ((ShelfShortcut.ModifierPair) -> Void)?

    private var globalMonitor: Any?
    private var localMonitor: Any?
    private var chords: [ShelfShortcut.ModifierPair: ModifierPairChordState] = [:]

    func start() {
        guard globalMonitor == nil, localMonitor == nil else { return }
        globalMonitor = NSEvent.addGlobalMonitorForEvents(matching: .flagsChanged) { [weak self] event in
            Task { @MainActor in self?.handle(event) }
        }
        localMonitor = NSEvent.addLocalMonitorForEvents(matching: .flagsChanged) { [weak self] event in
            self?.handle(event)
            return event
        }
    }

    func stop() {
        if let globalMonitor { NSEvent.removeMonitor(globalMonitor) }
        if let localMonitor { NSEvent.removeMonitor(localMonitor) }
        globalMonitor = nil
        localMonitor = nil
        chords.removeAll()
    }

    func handle(_ event: NSEvent, timestamp: Date = Date()) {
        let pair: ShelfShortcut.ModifierPair
        let flags: NSEvent.ModifierFlags
        let masks: (left: UInt, right: UInt)
        switch Int(event.keyCode) {
        case kVK_Command, kVK_RightCommand:
            (pair, flags, masks) = (.command, .command, (UInt(NX_DEVICELCMDKEYMASK), UInt(NX_DEVICERCMDKEYMASK)))
        case kVK_Option, kVK_RightOption:
            (pair, flags, masks) = (.option, .option, (UInt(NX_DEVICELALTKEYMASK), UInt(NX_DEVICERALTKEYMASK)))
        case kVK_Control, kVK_RightControl:
            (pair, flags, masks) = (.control, .control, (UInt(NX_DEVICELCTLKEYMASK), UInt(NX_DEVICERCTLKEYMASK)))
        case kVK_Shift, kVK_RightShift:
            (pair, flags, masks) = (.shift, .shift, (UInt(NX_DEVICELSHIFTKEYMASK), UInt(NX_DEVICERSHIFTKEYMASK)))
        default: return
        }
        let raw = event.modifierFlags.rawValue
        let hasDeviceFlags = raw & (masks.left | masks.right) != 0
        let down = event.modifierFlags.contains(flags)
        let left = down && (hasDeviceFlags
            ? raw & masks.left != 0
            : CGEventSource.keyState(.combinedSessionState, key: CGKeyCode(pair.keyCodes.left)))
        let right = down && (hasDeviceFlags
            ? raw & masks.right != 0
            : CGEventSource.keyState(.combinedSessionState, key: CGKeyCode(pair.keyCodes.right)))
        let triggered = chords[pair, default: ModifierPairChordState()]
            .update(left: left, right: right, timestamp: timestamp)
        let activeModifiers = event.modifierFlags.intersection([.command, .option, .control, .shift])
        if triggered, activeModifiers == flags { onTrigger?(pair) }
    }
}

/// Pure chord timing so the edge trigger and cooldown are testable without
/// relying on physical keys.
struct ModifierPairChordState {
    static let cooldown: TimeInterval = 0.8

    private var isHeld = false
    private var lastTriggeredAt: Date?

    mutating func update(left: Bool, right: Bool, timestamp: Date) -> Bool {
        let both = left && right
        guard both else {
            isHeld = false
            return false
        }
        guard !isHeld else { return false }
        isHeld = true
        if let lastTriggeredAt,
           timestamp.timeIntervalSince(lastTriggeredAt) < Self.cooldown {
            return false
        }
        lastTriggeredAt = timestamp
        return true
    }
}
