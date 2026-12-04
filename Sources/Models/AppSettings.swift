import AppKit
import Foundation
import Observation
import UniformTypeIdentifiers

protocol SettingOption: CaseIterable, Identifiable, Hashable, RawRepresentable where RawValue == String {
    var title: String { get }
}

enum ShelfPosition: String, SettingOption {
    case topRight = "top-right"
    case topLeft = "top-left"
    case bottomRight = "bottom-right"
    case bottomLeft = "bottom-left"
    case center
    case cursor

    var id: String { rawValue }

    var title: String {
        switch self {
        case .topRight: "右上角"
        case .topLeft: "左上角"
        case .bottomRight: "右下角"
        case .bottomLeft: "左下角"
        case .center: "中央"
        case .cursor: "靠近光标"
        }
    }
}

enum ShortcutAction: String, SettingOption {
    case toggle
    case spawn

    var id: String { rawValue }
    var title: String { self == .toggle ? "显示/隐藏 DropPoint" : "新建 DropPoint" }
}

enum DragDefaultAction: String, SettingOption {
    case copy
    case move

    var id: String { rawValue }
    var title: String { self == .copy ? "拷贝" : "移动" }
}

enum ShakeSensitivity: String, SettingOption {
    case low
    case medium
    case high

    var id: String { rawValue }
    var title: String {
        switch self {
        case .low: "微弱敏感 · 剧烈晃动"
        case .medium: "中度敏感 · 稍微晃动"
        case .high: "高敏感 · 轻微晃动"
        }
    }

    var requiredReversals: Int {
        switch self {
        case .low: 4
        case .medium: 3
        case .high: 2
        }
    }

    var minimumExcursion: CGFloat {
        switch self {
        case .low: 18
        case .medium: 10
        case .high: 6
        }
    }

    var samplingWindow: TimeInterval {
        switch self {
        case .low: 0.9
        case .medium: 0.75
        case .high: 0.65
        }
    }
}

enum WatchedFileCategory: String, SettingOption {
    case all
    case screenshots
    case documents

    var id: String { rawValue }

    var title: String {
        switch self {
        case .all: "全部文件"
        case .screenshots: "所有图片"
        case .documents: "文档与其他文件"
        }
    }

    func includes(_ url: URL) -> Bool {
        guard let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .contentTypeKey]),
              values.isRegularFile == true else { return false }
        let isImage = values.contentType?.conforms(to: .image) == true
        switch self {
        case .all: return true
        case .screenshots: return isImage
        case .documents: return !isImage
        }
    }
}

enum IdleSnapDelay: String, SettingOption {
    case off
    case fifteenSeconds
    case thirtySeconds
    case oneMinute
    case twoMinutes

    var id: String { rawValue }

    var title: String {
        switch self {
        case .off: "关闭"
        case .fifteenSeconds: "15 秒"
        case .thirtySeconds: "30 秒"
        case .oneMinute: "1 分钟"
        case .twoMinutes: "2 分钟"
        }
    }

    var seconds: TimeInterval {
        switch self {
        case .off: 0
        case .fifteenSeconds: 15
        case .thirtySeconds: 30
        case .oneMinute: 60
        case .twoMinutes: 120
        }
    }
}

enum ActivationModifier: String, SettingOption {
    case shift
    case option
    case control
    case command

    var id: String { rawValue }

    var title: String {
        switch self {
        case .shift: "⇧ Shift"
        case .option: "⌥ Option"
        case .control: "⌃ Control"
        case .command: "⌘ Command"
        }
    }

    var eventFlag: NSEvent.ModifierFlags {
        switch self {
        case .shift: .shift
        case .option: .option
        case .control: .control
        case .command: .command
        }
    }
}

enum FileDoubleClickAction: String, SettingOption {
    case open
    case reveal
    case none

    var id: String { rawValue }

    var title: String {
        switch self {
        case .open: "打开文件"
        case .reveal: "在 Finder 中显示"
        case .none: "不执行操作"
        }
    }
}

enum SnapCorner: String, SettingOption {
    case topRight
    case topLeft

    var id: String { rawValue }
    var title: String {
        switch self {
        case .topRight: "右上角"
        case .topLeft: "左上角"
        }
    }
}

@MainActor
@Observable
final class AppSettings {
    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private var isApplyingDraft = false
    @ObservationIgnored var onChange: (() -> Void)?

    var spawnOnLaunch: Bool { didSet { persistPropertyChange() } }
    var alwaysOnTop: Bool { didSet { persistPropertyChange() } }
    var shelfPosition: ShelfPosition { didSet { persistPropertyChange() } }
    @ObservationIgnored var recordRegisteredShortcut: ((ShelfShortcut) -> Void)?
    @ObservationIgnored var registerShelfShortcut: ((ShelfShortcut) -> String?)?
    @ObservationIgnored var registerScreenshotShortcut: ((ShelfShortcut?) -> String?)?
    var screenshotShortcut: ShelfShortcut? { didSet { persistPropertyChange() } }
    var effectiveScreenshotShortcut: ShelfShortcut? {
        if let screenshotShortcut { return screenshotShortcut }
        let standard = ShelfShortcut(pair: .command)
        return doubleCommandScreenshotEnabled && !standard.matches(shelfShortcut) ? standard : nil
    }
    var shelfShortcut: ShelfShortcut { didSet { persistPropertyChange() } }
    var shortcutAction: ShortcutAction { didSet { persistPropertyChange() } }
    var shakeActivationEnabled: Bool { didSet { persistPropertyChange() } }
    var shakeSensitivity: ShakeSensitivity { didSet { persistPropertyChange() } }
    var modifierActivationEnabled: Bool { didSet { persistPropertyChange() } }
    var activationModifier: ActivationModifier { didSet { persistPropertyChange() } }
    var dragAction: DragDefaultAction { didSet { persistPropertyChange() } }
    var doubleClickAction: FileDoubleClickAction { didSet { persistPropertyChange() } }
    var autoCollapseExpanded: Bool { didSet { persistPropertyChange() } }
    var focusShelfOnShow: Bool { didSet { persistPropertyChange() } }
    var keepsEmptyShelvesOpen: Bool { didSet { persistPropertyChange() } }
    var emptyShelfTimeout: Double { didSet { persistPropertyChange() } }
    var emptyAutoCloseDelay: TimeInterval? {
        keepsEmptyShelvesOpen || emptyShelfTimeout <= 0 ? nil : emptyShelfTimeout
    }
    var autoSnapAfterDrop: Bool { didSet { persistPropertyChange() } }
    var autoSnapAfterDropDelay: Double { didSet { persistPropertyChange() } }
    var snapCorner: SnapCorner { didSet { persistPropertyChange() } }
    var showMenuBarIcon: Bool { didSet { persistPropertyChange() } }
    var showInDock: Bool { didSet { persistPropertyChange() } }
    var showQuickActionBar: Bool { didSet { persistPropertyChange() } }
    var showsFileTypeLabel: Bool { didSet { persistPropertyChange() } }
    var doubleCommandScreenshotEnabled: Bool { didSet { persistPropertyChange() } }
    var instantActionsEnabled: Bool { didSet { persistPropertyChange() } }
    var pinnedShelves: [PinnedShelf] { didSet { persistCollections() } }
    var recentShelves: [RecentShelf] { didSet { persistCollections() } }
    var hiddenShelfMenuOptions: Set<ShelfMenuOption> { didSet { persistPropertyChange() } }
    var enabledActions: [ShelfAction] { didSet { persistPropertyChange() } }
    var customActions: [CustomShelfAction] { didSet { persistPropertyChange() } }
    var screenshotDetectionEnabled: Bool { didSet { persistPropertyChange() } }
    var watchedDirectories: [String] { didSet { persistPropertyChange() } }
    var watchedFileCategory: WatchedFileCategory { didSet { persistPropertyChange() } }
    var idleSnapDelay: IdleSnapDelay { didSet { persistPropertyChange() } }
    var debug: Bool { didSet { persistPropertyChange() } }

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        spawnOnLaunch = defaults.object(forKey: Keys.spawnOnLaunch) as? Bool ?? true
        alwaysOnTop = defaults.object(forKey: Keys.alwaysOnTop) as? Bool ?? true
        shelfPosition = ShelfPosition(
            rawValue: defaults.string(forKey: Keys.shelfPosition) ?? "cursor"
        ) ?? .cursor
        shelfShortcut = defaults.data(forKey: Keys.shelfShortcut)
            .flatMap { try? JSONDecoder().decode(ShelfShortcut.self, from: $0) } ?? .standard
        screenshotShortcut = defaults.data(forKey: Keys.screenshotShortcut)
            .flatMap { try? JSONDecoder().decode(ShelfShortcut.self, from: $0) }
        shortcutAction = ShortcutAction(
            rawValue: defaults.string(forKey: Keys.shortcutAction) ?? "spawn"
        ) ?? .spawn
        shakeActivationEnabled = defaults.object(forKey: Keys.shakeActivationEnabled) as? Bool ?? true
        shakeSensitivity = ShakeSensitivity(
            rawValue: defaults.string(forKey: Keys.shakeSensitivity) ?? "medium"
        ) ?? .medium
        modifierActivationEnabled = defaults.object(forKey: Keys.modifierActivationEnabled) as? Bool ?? true
        activationModifier = ActivationModifier(
            rawValue: defaults.string(forKey: Keys.activationModifier) ?? "shift"
        ) ?? .shift
        dragAction = DragDefaultAction(
            rawValue: defaults.string(forKey: Keys.dragAction) ?? "copy"
        ) ?? .copy
        doubleClickAction = FileDoubleClickAction(
            rawValue: defaults.string(forKey: Keys.doubleClickAction) ?? "open"
        ) ?? .open
        autoCollapseExpanded = defaults.object(forKey: Keys.autoCollapseExpanded) as? Bool ?? true
        focusShelfOnShow = defaults.object(forKey: Keys.focusShelfOnShow) as? Bool ?? false
        let savedEmptyShelfTimeout = defaults.object(forKey: Keys.emptyShelfTimeout) as? Double ?? 6
        keepsEmptyShelvesOpen = defaults.object(forKey: Keys.keepsEmptyShelvesOpen) as? Bool
            ?? (savedEmptyShelfTimeout == 0)
        emptyShelfTimeout = savedEmptyShelfTimeout > 0 ? min(max(savedEmptyShelfTimeout, 1), 30) : 6
        autoSnapAfterDrop = defaults.object(forKey: Keys.autoSnapAfterDrop) as? Bool ?? false
        autoSnapAfterDropDelay = min(
            max(defaults.object(forKey: Keys.autoSnapAfterDropDelay) as? Double ?? 0, 0),
            30
        )
        snapCorner = SnapCorner(
            rawValue: defaults.string(forKey: Keys.snapCorner) ?? "topRight"
        ) ?? .topRight
        showMenuBarIcon = defaults.object(forKey: Keys.showMenuBarIcon) as? Bool ?? true
        showInDock = defaults.object(forKey: Keys.showInDock) as? Bool ?? true
        showQuickActionBar = defaults.object(forKey: Keys.showQuickActionBar) as? Bool ?? true
        showsFileTypeLabel = defaults.object(forKey: Keys.showsFileTypeLabel) as? Bool ?? false
        doubleCommandScreenshotEnabled = defaults.object(forKey: Keys.doubleCommandScreenshotEnabled) as? Bool ?? true
        instantActionsEnabled = defaults.object(forKey: Keys.instantActionsEnabled) as? Bool ?? true
        if let data = defaults.data(forKey: Keys.pinnedShelves),
           let shelves = try? JSONDecoder().decode([PinnedShelf].self, from: data) {
            pinnedShelves = shelves
        } else {
            pinnedShelves = []
        }
        if let data = defaults.data(forKey: Keys.recentShelves),
           let shelves = try? JSONDecoder().decode([RecentShelf].self, from: data) {
            recentShelves = shelves
        } else {
            recentShelves = []
        }
        hiddenShelfMenuOptions = Set((defaults.stringArray(forKey: Keys.hiddenShelfMenuOptions) ?? [])
            .compactMap(ShelfMenuOption.init(rawValue:)))
        if let rawActions = defaults.array(forKey: Keys.enabledActions) as? [String] {
            var restoredActions = rawActions.compactMap(ShelfAction.init(rawValue:))
            if !defaults.bool(forKey: Keys.didAddImageCompressionAction),
               !restoredActions.contains(.compressImages) {
                restoredActions.append(.compressImages)
                restoredActions.sort {
                    ShelfAction.allCases.firstIndex(of: $0)!
                        < ShelfAction.allCases.firstIndex(of: $1)!
                }
                defaults.set(restoredActions.map(\.rawValue), forKey: Keys.enabledActions)
            }
            if !defaults.bool(forKey: Keys.didAddGroupInFolderAction),
               !restoredActions.contains(.groupInFolder) {
                restoredActions.append(.groupInFolder)
                defaults.set(restoredActions.map(\.rawValue), forKey: Keys.enabledActions)
            }
            enabledActions = restoredActions
        } else {
            enabledActions = ShelfAction.defaultActions
        }
        defaults.set(true, forKey: Keys.didAddImageCompressionAction)
        defaults.set(true, forKey: Keys.didAddGroupInFolderAction)
        if let data = defaults.data(forKey: Keys.customActions),
           let actions = try? JSONDecoder().decode([CustomShelfAction].self, from: data) {
            customActions = actions
        } else {
            customActions = []
        }
        screenshotDetectionEnabled = defaults.object(forKey: Keys.screenshotDetectionEnabled) as? Bool ?? true
        if let paths = defaults.array(forKey: Keys.watchedDirectories) as? [String] {
            watchedDirectories = paths
        } else {
            watchedDirectories = []
        }
        watchedFileCategory = WatchedFileCategory(
            rawValue: defaults.string(forKey: Keys.watchedFileCategory) ?? "all"
        ) ?? .all
        idleSnapDelay = IdleSnapDelay(
            rawValue: defaults.string(forKey: Keys.idleSnapDelay) ?? "oneMinute"
        ) ?? .oneMinute
        debug = defaults.object(forKey: Keys.debug) as? Bool ?? false
        // Fresh installs use the new defaults above. Upgrades keep explicit
        // Dock / launch choices; a version marker must not reset preferences.
        if !defaults.bool(forKey: Keys.didEnableWindowMode) {
            defaults.set(true, forKey: Keys.didEnableWindowMode)
        }
        // The main shortcut now creates a new shelf by default. One-time
        // migration makes the "new empty shelf" action work even when
        // another non-empty shelf is already visible.
        if !defaults.bool(forKey: Keys.didSelectSpawnShortcut) {
            shortcutAction = .spawn
            defaults.set(ShortcutAction.spawn.rawValue, forKey: Keys.shortcutAction)
            defaults.set(true, forKey: Keys.didSelectSpawnShortcut)
        }
    }

    func apply(_ draft: SettingsDraft) {
        guard draft != SettingsDraft(self) else { return }
        isApplyingDraft = true
        spawnOnLaunch = draft.spawnOnLaunch
        alwaysOnTop = draft.alwaysOnTop
        shelfPosition = draft.shelfPosition
        shortcutAction = draft.shortcutAction
        shakeActivationEnabled = draft.shakeActivationEnabled
        shakeSensitivity = draft.shakeSensitivity
        modifierActivationEnabled = draft.modifierActivationEnabled
        activationModifier = draft.activationModifier
        dragAction = draft.dragAction
        doubleClickAction = draft.doubleClickAction
        autoCollapseExpanded = draft.autoCollapseExpanded
        focusShelfOnShow = draft.focusShelfOnShow
        keepsEmptyShelvesOpen = draft.keepsEmptyShelvesOpen
        emptyShelfTimeout = draft.emptyShelfTimeout
        autoSnapAfterDrop = draft.autoSnapAfterDrop
        autoSnapAfterDropDelay = draft.autoSnapAfterDropDelay
        snapCorner = draft.snapCorner
        showMenuBarIcon = draft.showMenuBarIcon
        showInDock = draft.showInDock
        showQuickActionBar = draft.showQuickActionBar
        showsFileTypeLabel = draft.showsFileTypeLabel
        doubleCommandScreenshotEnabled = draft.doubleCommandScreenshotEnabled
        instantActionsEnabled = draft.instantActionsEnabled
        hiddenShelfMenuOptions = draft.hiddenShelfMenuOptions
        enabledActions = draft.enabledActions
        customActions = draft.customActions
        screenshotDetectionEnabled = draft.screenshotDetectionEnabled
        watchedDirectories = draft.watchedDirectories
        watchedFileCategory = draft.watchedFileCategory
        idleSnapDelay = draft.idleSnapDelay
        debug = draft.debug
        isApplyingDraft = false
        persist()
    }

    private func persistPropertyChange() {
        guard !isApplyingDraft else { return }
        persist()
    }

    private func persistCollections() {
        defaults.set(try? JSONEncoder().encode(pinnedShelves), forKey: Keys.pinnedShelves)
        defaults.set(try? JSONEncoder().encode(recentShelves), forKey: Keys.recentShelves)
    }

    private func persist() {
        defaults.set(spawnOnLaunch, forKey: Keys.spawnOnLaunch)
        defaults.set(alwaysOnTop, forKey: Keys.alwaysOnTop)
        defaults.set(shelfPosition.rawValue, forKey: Keys.shelfPosition)
        defaults.set(try? JSONEncoder().encode(shelfShortcut), forKey: Keys.shelfShortcut)
        defaults.set(screenshotShortcut.flatMap { try? JSONEncoder().encode($0) }, forKey: Keys.screenshotShortcut)
        defaults.set(shortcutAction.rawValue, forKey: Keys.shortcutAction)
        defaults.set(shakeActivationEnabled, forKey: Keys.shakeActivationEnabled)
        defaults.set(shakeSensitivity.rawValue, forKey: Keys.shakeSensitivity)
        defaults.set(modifierActivationEnabled, forKey: Keys.modifierActivationEnabled)
        defaults.set(activationModifier.rawValue, forKey: Keys.activationModifier)
        defaults.set(dragAction.rawValue, forKey: Keys.dragAction)
        defaults.set(doubleClickAction.rawValue, forKey: Keys.doubleClickAction)
        defaults.set(autoCollapseExpanded, forKey: Keys.autoCollapseExpanded)
        defaults.set(focusShelfOnShow, forKey: Keys.focusShelfOnShow)
        defaults.set(keepsEmptyShelvesOpen, forKey: Keys.keepsEmptyShelvesOpen)
        defaults.set(emptyShelfTimeout, forKey: Keys.emptyShelfTimeout)
        defaults.set(autoSnapAfterDrop, forKey: Keys.autoSnapAfterDrop)
        defaults.set(autoSnapAfterDropDelay, forKey: Keys.autoSnapAfterDropDelay)
        defaults.set(snapCorner.rawValue, forKey: Keys.snapCorner)
        defaults.set(showMenuBarIcon, forKey: Keys.showMenuBarIcon)
        defaults.set(showInDock, forKey: Keys.showInDock)
        defaults.set(showQuickActionBar, forKey: Keys.showQuickActionBar)
        defaults.set(showsFileTypeLabel, forKey: Keys.showsFileTypeLabel)
        defaults.set(doubleCommandScreenshotEnabled, forKey: Keys.doubleCommandScreenshotEnabled)
        defaults.set(instantActionsEnabled, forKey: Keys.instantActionsEnabled)
        defaults.set(hiddenShelfMenuOptions.map(\.rawValue).sorted(), forKey: Keys.hiddenShelfMenuOptions)
        defaults.set(enabledActions.map(\.rawValue), forKey: Keys.enabledActions)
        defaults.set(try? JSONEncoder().encode(customActions), forKey: Keys.customActions)
        defaults.set(screenshotDetectionEnabled, forKey: Keys.screenshotDetectionEnabled)
        defaults.set(watchedDirectories, forKey: Keys.watchedDirectories)
        defaults.set(watchedFileCategory.rawValue, forKey: Keys.watchedFileCategory)
        defaults.set(idleSnapDelay.rawValue, forKey: Keys.idleSnapDelay)
        defaults.set(debug, forKey: Keys.debug)
        onChange?()
    }

    private enum Keys {
        static let spawnOnLaunch = "spawnOnLaunch"
        static let alwaysOnTop = "alwaysOnTop"
        static let shelfPosition = "shelfPosition"
        static let shelfShortcut = "shelfShortcut"
        static let screenshotShortcut = "screenshotShortcut"
        static let shortcutAction = "shortcutAction"
        static let shakeActivationEnabled = "shakeActivationEnabled"
        static let shakeSensitivity = "shakeSensitivity"
        static let modifierActivationEnabled = "modifierActivationEnabled"
        static let activationModifier = "activationModifier"
        static let dragAction = "dragAction"
        static let doubleClickAction = "doubleClickAction"
        static let autoCollapseExpanded = "autoCollapseExpanded"
        static let focusShelfOnShow = "focusShelfOnShow"
        static let keepsEmptyShelvesOpen = "keepsEmptyShelvesOpen"
        static let emptyShelfTimeout = "emptyShelfTimeout"
        // Earlier builds persisted an inaccessible `true` default under
        // `autoSnapAfterDrop`. A new key restores user choice on upgrade.
        static let autoSnapAfterDrop = "autoSnapAfterDropEnabled"
        static let autoSnapAfterDropDelay = "autoSnapAfterDropDelay"
        static let snapCorner = "snapCorner"
        static let showMenuBarIcon = "showMenuBarIcon"
        static let showInDock = "showInDock"
        static let showQuickActionBar = "showQuickActionBar"
        static let showsFileTypeLabel = "showsFileTypeLabel"
        static let doubleCommandScreenshotEnabled = "doubleCommandScreenshotEnabled"
        static let pinnedShelves = "pinnedShelves"
        static let recentShelves = "recentShelves"
        static let instantActionsEnabled = "instantActionsEnabled"
        static let hiddenShelfMenuOptions = "hiddenShelfMenuOptions"
        static let didAddGroupInFolderAction = "didAddGroupInFolderAction"
        static let enabledActions = "enabledActions"
        static let didAddImageCompressionAction = "didAddImageCompressionAction"
        static let customActions = "customActions"
        static let screenshotDetectionEnabled = "screenshotDetectionEnabled"
        static let watchedDirectories = "watchedDirectories"
        static let watchedFileCategory = "watchedFileCategory"
        static let idleSnapDelay = "idleSnapDelay"
        static let debug = "debug"
        static let didEnableWindowMode = "didEnableWindowModeV2"
        static let didSelectSpawnShortcut = "didSelectSpawnShortcutV2"
    }
}

struct SettingsDraft: Equatable {
    var spawnOnLaunch: Bool
    var alwaysOnTop: Bool
    var shelfPosition: ShelfPosition
    var shortcutAction: ShortcutAction
    var shakeActivationEnabled: Bool
    var shakeSensitivity: ShakeSensitivity
    var modifierActivationEnabled: Bool
    var activationModifier: ActivationModifier
    var dragAction: DragDefaultAction
    var doubleClickAction: FileDoubleClickAction
    var autoCollapseExpanded: Bool
    var focusShelfOnShow: Bool
    var keepsEmptyShelvesOpen: Bool
    var emptyShelfTimeout: Double
    var autoSnapAfterDrop: Bool
    var autoSnapAfterDropDelay: Double
    var snapCorner: SnapCorner
    var showMenuBarIcon: Bool
    var showInDock: Bool
    var showQuickActionBar: Bool
    var showsFileTypeLabel: Bool
    var doubleCommandScreenshotEnabled: Bool
    var instantActionsEnabled: Bool
    var hiddenShelfMenuOptions: Set<ShelfMenuOption>
    var enabledActions: [ShelfAction]
    var customActions: [CustomShelfAction]
    var screenshotDetectionEnabled: Bool
    var watchedDirectories: [String]
    var watchedFileCategory: WatchedFileCategory
    var idleSnapDelay: IdleSnapDelay
    var debug: Bool

    @MainActor
    init(_ settings: AppSettings) {
        spawnOnLaunch = settings.spawnOnLaunch
        alwaysOnTop = settings.alwaysOnTop
        shelfPosition = settings.shelfPosition
        shortcutAction = settings.shortcutAction
        shakeActivationEnabled = settings.shakeActivationEnabled
        shakeSensitivity = settings.shakeSensitivity
        modifierActivationEnabled = settings.modifierActivationEnabled
        activationModifier = settings.activationModifier
        dragAction = settings.dragAction
        doubleClickAction = settings.doubleClickAction
        autoCollapseExpanded = settings.autoCollapseExpanded
        focusShelfOnShow = settings.focusShelfOnShow
        keepsEmptyShelvesOpen = settings.keepsEmptyShelvesOpen
        emptyShelfTimeout = settings.emptyShelfTimeout
        autoSnapAfterDrop = settings.autoSnapAfterDrop
        autoSnapAfterDropDelay = settings.autoSnapAfterDropDelay
        snapCorner = settings.snapCorner
        showMenuBarIcon = settings.showMenuBarIcon
        showInDock = settings.showInDock
        showQuickActionBar = settings.showQuickActionBar
        showsFileTypeLabel = settings.showsFileTypeLabel
        doubleCommandScreenshotEnabled = settings.doubleCommandScreenshotEnabled
        instantActionsEnabled = settings.instantActionsEnabled
        hiddenShelfMenuOptions = settings.hiddenShelfMenuOptions
        enabledActions = settings.enabledActions
        customActions = settings.customActions
        screenshotDetectionEnabled = settings.screenshotDetectionEnabled
        watchedDirectories = settings.watchedDirectories
        watchedFileCategory = settings.watchedFileCategory
        idleSnapDelay = settings.idleSnapDelay
        debug = settings.debug
    }
}
