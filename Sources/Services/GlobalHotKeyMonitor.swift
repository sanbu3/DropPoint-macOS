import Carbon.HIToolbox
import Foundation

@MainActor
final class GlobalHotKeyMonitor {
    enum HoveredShelfShortcutAction: Equatable {
        case paste
        case preview
    }

    struct HoveredShelfShortcutBinding: Equatable {
        let action: HoveredShelfShortcutAction
        let keyCode: UInt32
        let modifiers: UInt32
    }

    static let hoveredShelfShortcutBindings = [
        HoveredShelfShortcutBinding(
            action: .paste,
            keyCode: UInt32(kVK_ANSI_V),
            modifiers: UInt32(cmdKey)
        ),
        HoveredShelfShortcutBinding(
            action: .preview,
            keyCode: UInt32(kVK_Space),
            modifiers: 0
        ),
    ]

    var onRecordShortcut: ((ShelfShortcut) -> Bool)?
    var onScreenshotShortcut: (() -> Void)?
    var onMainShortcut: (() -> Void)?
    var onClipboardShortcut: (() -> Void)?
    var onRestoreShortcut: (() -> Void)?
    var onHoveredShelfPasteShortcut: (() -> Void)?
    var onHoveredShelfPreviewShortcut: (() -> Void)?

    private var eventHandler: EventHandlerRef?
    private var screenshotShortcut: ShelfShortcut?
    private var screenshotHotKey: EventHotKeyRef?
    private var mainShortcut: ShelfShortcut?
    private var mainHotKey: EventHotKeyRef?
    private var clipboardHotKey: EventHotKeyRef?
    private var restoreHotKey: EventHotKeyRef?
    private var hoveredShelfPasteHotKey: EventHotKeyRef?
    private var hoveredShelfPreviewHotKey: EventHotKeyRef?
    private(set) var registrationErrors: [String] = []

    var registrationErrorMessage: String? {
        registrationErrors.isEmpty ? nil : registrationErrors.joined(separator: "\n")
    }

    func start(shortcut: ShelfShortcut = .standard, screenshotShortcut: ShelfShortcut? = nil) {
        guard eventHandler == nil else { return }
        registrationErrors.removeAll()
        AppDiagnostics.record("hotkeys-start", category: "Input")

        var eventType = EventTypeSpec(
            eventClass: OSType(kEventClassKeyboard),
            eventKind: UInt32(kEventHotKeyPressed)
        )
        let handlerStatus = InstallEventHandler(
            GetApplicationEventTarget(),
            { _, event, userData -> OSStatus in
                guard let event, let userData else { return OSStatus(eventNotHandledErr) }
                var hotKeyID = EventHotKeyID()
                let status = GetEventParameter(
                    event,
                    EventParamName(kEventParamDirectObject),
                    EventParamType(typeEventHotKeyID),
                    nil,
                    MemoryLayout<EventHotKeyID>.size,
                    nil,
                    &hotKeyID
                )
                guard status == noErr else { return status }
                let monitor = Unmanaged<GlobalHotKeyMonitor>.fromOpaque(userData).takeUnretainedValue()
                Task { @MainActor in monitor.handle(hotKeyID.id) }
                return noErr
            },
            1,
            &eventType,
            Unmanaged.passUnretained(self).toOpaque(),
            &eventHandler
        )
        guard handlerStatus == noErr else {
            AppDiagnostics.record("hotkey-handler-failed", category: "Input", fields: ["status": String(handlerStatus)])
            registrationErrors.append("无法安装快捷键事件处理器（错误 \(handlerStatus)）")
            return
        }

        let signature = fourCharacterCode("DPNT")
        let mainStatus = setMainShortcut(shortcut)
        if mainStatus != noErr {
            registrationErrors.append("\(shortcut.label) 无法注册（错误 \(mainStatus)）")
        }

        if let screenshotShortcut {
            let status = setScreenshotShortcut(screenshotShortcut)
            if status != noErr {
                registrationErrors.append("截图快捷键 \(screenshotShortcut.label)：\(Self.registrationFailure(status))")
            }
        }

        let clipboardID = EventHotKeyID(signature: signature, id: 2)
        let clipboardStatus = RegisterEventHotKey(
            UInt32(kVK_ANSI_A),
            UInt32(shiftKey | optionKey),
            clipboardID,
            GetApplicationEventTarget(),
            0,
            &clipboardHotKey
        )
        if clipboardStatus != noErr {
            AppDiagnostics.record("hotkey-registration-failed", category: "Input", fields: ["action": "clipboard", "status": String(clipboardStatus)])
            registrationErrors.append("⌥⇧A 已被其他应用占用（错误 \(clipboardStatus)）")
        }

        let restoreID = EventHotKeyID(signature: signature, id: 3)
        let restoreStatus = RegisterEventHotKey(
            UInt32(kVK_ANSI_T),
            UInt32(cmdKey | shiftKey),
            restoreID,
            GetApplicationEventTarget(),
            0,
            &restoreHotKey
        )
        if restoreStatus != noErr {
            AppDiagnostics.record("hotkey-registration-failed", category: "Input", fields: ["action": "restore", "status": String(restoreStatus)])
            registrationErrors.append("⇧⌘T 已被其他应用占用（错误 \(restoreStatus)）")
        }
    }

    @discardableResult
    func setMainShortcut(_ shortcut: ShelfShortcut) -> OSStatus {
        guard !shortcut.matches(screenshotShortcut) else { return OSStatus(eventHotKeyExistsErr) }
        return replace(shortcut, id: 1, current: &mainShortcut, hotKey: &mainHotKey)
    }

    @discardableResult
    func setScreenshotShortcut(_ shortcut: ShelfShortcut?) -> OSStatus {
        guard shortcut?.matches(mainShortcut) != true else { return OSStatus(eventHotKeyExistsErr) }
        return replace(shortcut, id: 6, current: &screenshotShortcut, hotKey: &screenshotHotKey)
    }

    static func registrationFailure(_ status: OSStatus) -> String {
        if status == OSStatus(eventHotKeyExistsErr) { return "快捷键已被占用，请试试其他组合。" }
        return "macOS 无法注册此快捷键（错误 \(status)），请试试其他组合。"
    }

    private func replace(_ shortcut: ShelfShortcut?, id: UInt32, current: inout ShelfShortcut?,
                         hotKey: inout EventHotKeyRef?) -> OSStatus {
        if let shortcut {
            guard eventHandler != nil, !shortcut.conflictsWithApp else { return OSStatus(paramErr) }
            if shortcut.matches(current) { return noErr }
            if shortcut.modifierPair != nil {
                if let hotKey { UnregisterEventHotKey(hotKey) }
                hotKey = nil
                current = shortcut
                return noErr
            }
            let identifier = EventHotKeyID(signature: fourCharacterCode("DPNT"), id: id)
            var replacement: EventHotKeyRef?
            let status = RegisterEventHotKey(shortcut.keyCode, shortcut.modifiers, identifier,
                                             GetApplicationEventTarget(), UInt32(kEventHotKeyExclusive), &replacement)
            guard status == noErr else {
                AppDiagnostics.record("hotkey-registration-failed", category: "Input",
                                      fields: ["id": String(id), "status": String(status)])
                return status
            }
            if let hotKey { UnregisterEventHotKey(hotKey) }
            hotKey = replacement
        } else {
            if let hotKey { UnregisterEventHotKey(hotKey) }
            hotKey = nil
        }
        current = shortcut
        return noErr
    }

    func stop() {
        AppDiagnostics.record("hotkeys-stop", category: "Input")
        if let screenshotHotKey { UnregisterEventHotKey(screenshotHotKey) }
        if let mainHotKey { UnregisterEventHotKey(mainHotKey) }
        if let clipboardHotKey { UnregisterEventHotKey(clipboardHotKey) }
        if let restoreHotKey { UnregisterEventHotKey(restoreHotKey) }
        if let hoveredShelfPasteHotKey { UnregisterEventHotKey(hoveredShelfPasteHotKey) }
        if let hoveredShelfPreviewHotKey { UnregisterEventHotKey(hoveredShelfPreviewHotKey) }
        if let eventHandler { RemoveEventHandler(eventHandler) }
        screenshotShortcut = nil
        screenshotHotKey = nil
        mainShortcut = nil
        mainHotKey = nil
        clipboardHotKey = nil
        restoreHotKey = nil
        hoveredShelfPasteHotKey = nil
        hoveredShelfPreviewHotKey = nil
        eventHandler = nil
    }

    func setHoveredShelfShortcutsEnabled(_ enabled: Bool) {
        if !enabled {
            if let hoveredShelfPasteHotKey { UnregisterEventHotKey(hoveredShelfPasteHotKey) }
            if let hoveredShelfPreviewHotKey { UnregisterEventHotKey(hoveredShelfPreviewHotKey) }
            hoveredShelfPasteHotKey = nil
            hoveredShelfPreviewHotKey = nil
            return
        }
        guard eventHandler != nil else { return }

        let bindings = Self.hoveredShelfShortcutBindings
        if hoveredShelfPasteHotKey == nil {
            let pasteID = EventHotKeyID(signature: fourCharacterCode("DPNT"), id: 4)
            let status = RegisterEventHotKey(
                bindings[0].keyCode,
                bindings[0].modifiers,
                pasteID,
                GetApplicationEventTarget(),
                0,
                &hoveredShelfPasteHotKey
            )
            if status != noErr { hoveredShelfPasteHotKey = nil }
        }
        if hoveredShelfPreviewHotKey == nil {
            let previewID = EventHotKeyID(signature: fourCharacterCode("DPNT"), id: 5)
            let status = RegisterEventHotKey(
                bindings[1].keyCode,
                bindings[1].modifiers,
                previewID,
                GetApplicationEventTarget(),
                0,
                &hoveredShelfPreviewHotKey
            )
            if status != noErr { hoveredShelfPreviewHotKey = nil }
        }
    }

    private func handle(_ id: UInt32) {
        let binding: ShelfShortcut?
        switch id {
        case 1: binding = mainShortcut
        case 2: binding = ShelfShortcut(keyCode: UInt32(kVK_ANSI_A), modifiers: UInt32(shiftKey | optionKey), label: "⌥⇧A")
        case 3: binding = ShelfShortcut(keyCode: UInt32(kVK_ANSI_T), modifiers: UInt32(cmdKey | shiftKey), label: "⇧⌘T")
        case 4: binding = ShelfShortcut(keyCode: UInt32(kVK_ANSI_V), modifiers: UInt32(cmdKey), label: "⌘V")
        case 6: binding = screenshotShortcut
        default: binding = nil
        }
        if let binding, onRecordShortcut?(binding) == true { return }
        if id == 1 { onMainShortcut?() }
        else if id == 2 { onClipboardShortcut?() }
        else if id == 3 { onRestoreShortcut?() }
        else if id == 4 { onHoveredShelfPasteShortcut?() }
        else if id == 5 { onHoveredShelfPreviewShortcut?() }
        else if id == 6 { onScreenshotShortcut?() }
    }

    private func fourCharacterCode(_ value: String) -> OSType {
        value.utf8.prefix(4).reduce(0) { ($0 << 8) | OSType($1) }
    }
}
