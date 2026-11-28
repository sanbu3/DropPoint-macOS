import AppKit
import QuickLookUI
import SwiftUI

@MainActor
private final class QuickLookPreviewController: NSObject, @preconcurrency QLPreviewPanelDataSource {
    private var urls: [URL] = []
    private weak var owner: AnyObject?
    private var ownerWindowProvider: (() -> NSWindow?)?
    private var keyMonitor: Any?

    func show(
        _ url: URL,
        for owner: AnyObject,
        restoring ownerWindow: @escaping () -> NSWindow?
    ) {
        guard url.isFileURL, let panel = QLPreviewPanel.shared() else { return }
        self.owner = owner
        ownerWindowProvider = ownerWindow
        urls = [url]
        panel.dataSource = self
        panel.reloadData()
        panel.currentPreviewItemIndex = 0
        installKeyMonitor()
        NSApp.activate(ignoringOtherApps: true)
        panel.makeKeyAndOrderFront(nil)
    }

    func isShowing(for owner: AnyObject) -> Bool {
        guard self.owner === owner else { return false }
        guard QLPreviewPanel.sharedPreviewPanelExists(),
              QLPreviewPanel.shared()?.isVisible == true else {
            resetOwnership()
            return false
        }
        return true
    }

    func close(ifOwnedBy owner: AnyObject) {
        guard self.owner === owner else { return }
        if QLPreviewPanel.sharedPreviewPanelExists() {
            QLPreviewPanel.shared()?.orderOut(nil)
        }
        resetOwnership()
    }

    func numberOfPreviewItems(in panel: QLPreviewPanel!) -> Int {
        urls.count
    }

    func previewPanel(
        _ panel: QLPreviewPanel!,
        previewItemAt index: Int
    ) -> (any QLPreviewItem)! {
        guard urls.indices.contains(index) else { return nil }
        return urls[index] as NSURL
    }

    private func installKeyMonitor() {
        guard keyMonitor == nil else { return }
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self,
                  QLPreviewPanel.sharedPreviewPanelExists(),
                  event.window === QLPreviewPanel.shared(),
                  event.keyCode == 49,
                  event.modifierFlags.intersection([.command, .option, .control, .shift]).isEmpty
            else { return event }

            let ownerWindow = self.ownerWindowProvider?()
            if let owner = self.owner {
                self.close(ifOwnedBy: owner)
            }
            ownerWindow?.makeKeyAndOrderFront(nil)
            return nil
        }
    }

    private func resetOwnership() {
        owner = nil
        ownerWindowProvider = nil
        urls.removeAll()
        if let keyMonitor {
            NSEvent.removeMonitor(keyMonitor)
            self.keyMonitor = nil
        }
        if QLPreviewPanel.sharedPreviewPanelExists() {
            QLPreviewPanel.shared()?.dataSource = nil
        }
    }
}

private final class DropPointSettingsWindow: NSWindow {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { true }
}

enum ShelfCreationSource {
    case manual
    case watchedDirectory
    case screenshot

    func position(default defaultPosition: ShelfPosition) -> ShelfPosition {
        switch self {
        case .manual: return defaultPosition
        case .watchedDirectory, .screenshot: return .topRight
        }
    }
}

struct ShelfHoverPasteTargetState {
    private(set) var target: ObjectIdentifier?

    @discardableResult
    mutating func update(_ identifier: ObjectIdentifier, isInside: Bool) -> Bool {
        let wasAvailable = target != nil
        if isInside {
            target = identifier
        } else if target == identifier {
            target = nil
        }
        return wasAvailable != (target != nil)
    }
}

@MainActor
final class ShelfWindowManager {
    let settings: AppSettings
    let inputMonitoringPermission: InputMonitoringPermissionService
    let screenRecordingPermission: ScreenRecordingPermissionService
    var onInternalDragActivityChanged: ((Bool) -> Void)?
    var onPasteHoverAvailabilityChanged: ((Bool) -> Void)?
    private(set) var internalDragCount = 0

    private var shelves: [ShelfWindowController] = []
    private weak var lastInteractedShelf: ShelfWindowController?
    private var settingsWindowController: NSWindowController?
    private var permissionGuideController: PermissionGuideWindowController?
    private let quickLookPreviewController = QuickLookPreviewController()
    private var emptyAutoCloseTimers: [ObjectIdentifier: DispatchWorkItem] = [:]
    private var appliedEmptyAutoCloseDelay: TimeInterval?
    private var idleSnapTimers: [ObjectIdentifier: DispatchWorkItem] = [:]
    private var postDropSnapTimers: [ObjectIdentifier: DispatchWorkItem] = [:]
    private var transientIDs = Set<ObjectIdentifier>()
    private var shakeGeneratedIDs = Set<ObjectIdentifier>()
    private var pasteTargetState = ShelfHoverPasteTargetState()
    private var isCapturingScreenshot = false
    private lazy var screenshotSound = NSSound(
        contentsOf: URL(fileURLWithPath: "/System/Library/Components/CoreAudio.component/Contents/SharedSupport/SystemSounds/system/Shutter.aif"),
        byReference: true
    ) ?? NSSound(named: "Tink")

    init(
        settings: AppSettings,
        inputMonitoringPermission: InputMonitoringPermissionService,
        screenRecordingPermission: ScreenRecordingPermissionService
    ) {
        self.settings = settings
        self.inputMonitoringPermission = inputMonitoringPermission
        self.screenRecordingPermission = screenRecordingPermission
        appliedEmptyAutoCloseDelay = settings.emptyAutoCloseDelay
        inputMonitoringPermission.onShowGuide = { [weak self] in self?.showPermissionGuide() }
        inputMonitoringPermission.onWillRelaunch = { [weak self] in self?.preserveShelvesForRelaunch() }
        screenRecordingPermission.onWillRelaunch = { [weak self] in self?.preserveShelvesForRelaunch() }
        debugLog("SNAP: ShelfWindowManager init")
    }

    var hasShelves: Bool { !shelves.isEmpty }
    var isInternalDragActive: Bool { internalDragCount > 0 }
    var canRestoreLastClosedShelf: Bool { !settings.recentShelves.isEmpty }

    @discardableResult
    func spawnFromShake() -> ShelfWindowController? {
        guard ShelfActivationPolicy.allowsShakeSpawn(hasOpenShelf: hasShelves) else {
            return nil
        }
        let controller = spawn(forcePosition: .cursor, transient: true)
        shakeGeneratedIDs.insert(ObjectIdentifier(controller))
        return controller
    }

    func finishExternalFileDrag() {
        let endedDragIDs = shakeGeneratedIDs
        guard !endedDragIDs.isEmpty else { return }
        let dropLocation = NSEvent.mouseLocation

        for controller in shelves {
            let identifier = ObjectIdentifier(controller)
            guard endedDragIDs.contains(identifier) else { continue }

            if controller.window?.frame.contains(dropLocation) == true {
                // Browser image drops may clear isDropTargeted and finish their
                // asynchronous pasteboard delivery after the global mouse-up.
                // Releasing inside this shelf is sufficient proof of intent.
                shakeGeneratedIDs.remove(identifier)
                continue
            }

            shakeGeneratedIDs.remove(identifier)
            if canAutoCloseEmptyShelf(controller) {
                controller.closeAnimated()
            }
        }
    }

    @discardableResult
    func spawn(
        urls: [URL] = [],
        forcePosition: ShelfPosition? = nil,
        transient: Bool = false,
        source: ShelfCreationSource = .manual,
        name: String = "",
        tint: ShelfTint = .blue,
        pinnedShelfID: UUID? = nil
    ) -> ShelfWindowController {
        if transient {
            closeEmptyShelves()
        }
        let resolvedPosition = forcePosition ?? source.position(default: settings.shelfPosition)
        let controller = makeShelf(name: name, tint: tint, pinnedShelfID: pinnedShelfID)
        let screen = targetScreen(for: resolvedPosition)
        let placementArea: NSRect
        switch source {
        case .manual:
            placementArea = screen?.visibleFrame ?? NSRect(origin: .zero, size: ShelfGeometry.compactSize)
        case .watchedDirectory, .screenshot:
            placementArea = ShelfGeometry.dockingArea(in: screen?.visibleFrame ?? NSRect(origin: .zero, size: ShelfGeometry.compactSize))
        }
        let base = ShelfGeometry.origin(
            for: resolvedPosition,
            in: placementArea,
            cursor: NSEvent.mouseLocation
        )
        let origin = cascadedOrigin(from: base, in: placementArea)
        shelves.append(controller)
        AppDiagnostics.record("shelf-created", category: "Window", fields: ["shelf": controller.store.diagnosticID, "items": String(urls.count), "transient": String(transient)])
        controller.show(at: origin, activating: false)
        if !urls.isEmpty { controller.store.add(urls: urls) }
        if transient {
            transientIDs.insert(ObjectIdentifier(controller))
            debugLog("SNAP: spawned transient")
        }
        scheduleIdleSnap(controller)
        scheduleEmptyAutoClose(controller)
        return controller
    }

    func addFromCommand(
        _ candidates: [(path: String, item: ShelfItem?)],
        to target: ShelfCommand.Target
    ) -> ShelfCommand.Response {
        let openShelves = shelves.filter { !$0.isClosing && !transientIDs.contains(ObjectIdentifier($0)) }
        let destination: ShelfWindowController?
        switch target {
        case .new:
            destination = nil
        case .active:
            let visible = openShelves.filter { $0.window?.isVisible == true }
            guard let active = visible.first(where: { $0.window?.isKeyWindow == true })
                ?? visible.first(where: { $0 === lastInteractedShelf })
                ?? visible.last else {
                return ShelfCommand.Response(error: "当前没有可见的文件架。可用 --new 新建。")
            }
            destination = active
        case .named(let name):
            let matches = openShelves.filter { $0.store.shelfName == name }
            guard let match = matches.first, matches.count == 1 else {
                let reason = matches.isEmpty ? "找不到已打开的文件架「\(name)」。" : "有多个文件架名为「\(name)」。"
                return ShelfCommand.Response(error: reason)
            }
            destination = match
        }

        var seen = Set(destination?.store.items.map(\.id) ?? [])
        var additions: [ShelfItem] = []
        let results = candidates.map { path, item -> ShelfCommand.ItemResult in
            guard let item else { return .init(path: path, status: .unavailable) }
            guard seen.insert(item.id).inserted else { return .init(path: path, status: .duplicate) }
            additions.append(item)
            return .init(path: path, status: .added)
        }
        let controller = destination ?? (additions.isEmpty ? nil : spawn())
        controller?.store.appendItems(additions)
        return ShelfCommand.Response(shelf: controller?.store.displayTitle, items: results)
    }

    private func closeEmptyShelves() {
        for controller in shelves where canAutoCloseEmptyShelf(controller) {
            controller.closeAnimated()
        }
    }

    private func canAutoCloseEmptyShelf(_ controller: ShelfWindowController) -> Bool {
        settings.emptyAutoCloseDelay != nil
            && !controller.store.isDropTargeted
            && !controller.store.showsDragActions
            && controller.store.items.isEmpty
            && controller.store.trashAnimationID == nil
            && !controller.store.keepsEmptyShelfAfterOptionClear
    }

    private func scheduleEmptyAutoClose(_ controller: ShelfWindowController) {
        cancelEmptyAutoClose(controller)
        guard let timeout = settings.emptyAutoCloseDelay, canAutoCloseEmptyShelf(controller) else { return }
        let identifier = ObjectIdentifier(controller)
        let workItem = DispatchWorkItem { [weak self, weak controller] in
            guard let self else { return }
            self.emptyAutoCloseTimers.removeValue(forKey: identifier)
            guard let controller, self.canAutoCloseEmptyShelf(controller),
                  self.shelves.contains(where: { $0 === controller }) else { return }
            controller.closeAnimated()
        }
        emptyAutoCloseTimers[identifier] = workItem
        DispatchQueue.main.asyncAfter(deadline: .now() + timeout, execute: workItem)
    }

    private func cancelEmptyAutoClose(_ controller: ShelfWindowController) {
        if let item = emptyAutoCloseTimers.removeValue(forKey: ObjectIdentifier(controller)) {
            item.cancel()
        }
    }

    private func scheduleIdleSnap(_ controller: ShelfWindowController) {
        cancelIdleSnap(controller)
        let delay = settings.idleSnapDelay.seconds
        guard ShelfIdlePolicy.shouldSchedule(delay: delay) else { return }
        let workItem = DispatchWorkItem { [weak self, weak controller] in
            guard let self, let controller,
                  self.shelves.contains(where: { $0 === controller }) else { return }
            self.idleSnapTimers.removeValue(forKey: ObjectIdentifier(controller))
            guard !controller.store.isDraggingOut, !controller.store.isDropTargeted, !controller.store.showsDragActions,
                  !controller.store.isOptionClearActive, !controller.store.isDismissGestureActive else {
                self.scheduleIdleSnap(controller)
                return
            }
            self.snapToTopRight(controller)
            if controller.store.items.isEmpty {
                self.scheduleEmptyAutoClose(controller)
            }
        }
        idleSnapTimers[ObjectIdentifier(controller)] = workItem
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: workItem)
    }

    private func cancelIdleSnap(_ controller: ShelfWindowController) {
        idleSnapTimers.removeValue(forKey: ObjectIdentifier(controller))?.cancel()
    }

    private func schedulePostDropSnap(_ controller: ShelfWindowController) {
        cancelPostDropSnap(controller)
        guard settings.autoSnapAfterDrop else { return }

        let identifier = ObjectIdentifier(controller)
        let workItem = DispatchWorkItem { [weak self, weak controller] in
            guard let self, let controller else { return }
            self.postDropSnapTimers.removeValue(forKey: identifier)
            guard self.settings.autoSnapAfterDrop,
                  self.shelves.contains(where: { $0 === controller }),
                  !controller.store.isDraggingOut,
                  controller.window?.isVisible == true else { return }
            self.snapAfterDrop(controller)
        }
        postDropSnapTimers[identifier] = workItem
        DispatchQueue.main.asyncAfter(
            deadline: .now() + max(0, settings.autoSnapAfterDropDelay),
            execute: workItem
        )
    }

    private func cancelPostDropSnap(_ controller: ShelfWindowController) {
        postDropSnapTimers.removeValue(forKey: ObjectIdentifier(controller))?.cancel()
    }

    func toggleShelves() {
        guard !shelves.isEmpty else {
            spawn()
            return
        }
        let shouldHide = shelves.contains { $0.window?.isVisible == true }
        if shouldHide {
            shelves.forEach { $0.orderOutAnimated() }
        } else {
            if settings.shelfPosition == .cursor { repositionNearCursor() }
            for controller in shelves {
                controller.showExistingAnimated(activating: false)
            }
        }
    }

    func closeAll() {
        shelves.forEach { $0.closeAnimated() }
    }

    func restoreLastClosedShelf() {
        guard let recent = settings.recentShelves.first else { return }
        restore(recent: recent)
    }

    func pasteClipboardIntoHoveredShelf() {
        guard let controller = hoveredShelfController() else { return }
        Task { @MainActor [weak self, weak controller] in
            let urls = await ClipboardService.fileURLs()
            guard let self, let controller, self.shelves.contains(where: { $0 === controller }) else { return }
            guard !urls.isEmpty else { NSSound.beep(); return }
            controller.store.add(urls: urls)
            self.cancelEmptyAutoClose(controller)
            self.scheduleIdleSnap(controller)
        }
    }

    func previewHoveredShelf() {
        guard let controller = hoveredShelfController() else { return }
        if quickLookPreviewController.isShowing(for: controller) {
            quickLookPreviewController.close(ifOwnedBy: controller)
            return
        }
        guard controller.store.previewSelection() else {
            NSSound.beep()
            return
        }
        scheduleIdleSnap(controller)
    }

    func updateAlwaysOnTop() {
        shelves.forEach { $0.setAlwaysOnTop(settings.alwaysOnTop) }
    }

    func updateDragAction(_ action: DragDefaultAction) {
        shelves.forEach { $0.store.dragAction = action }
    }

    func updateInteractions() {
        shelves.forEach { applySettings(to: $0.store) }
        shelves.forEach(scheduleIdleSnap)
        if appliedEmptyAutoCloseDelay != settings.emptyAutoCloseDelay {
            appliedEmptyAutoCloseDelay = settings.emptyAutoCloseDelay
            shelves.forEach(scheduleEmptyAutoClose)
        }
    }

    // MARK: - Pinned and recent shelves

    private func togglePin(_ controller: ShelfWindowController) {
        let store = controller.store
        if let pinnedID = store.pinnedShelfID {
            store.pinnedShelfID = nil
            settings.pinnedShelves.removeAll { $0.id == pinnedID }
        } else {
            guard !store.items.isEmpty else {
                NSSound.beep()
                return
            }
            let pin = PinnedShelf(
                name: store.displayTitle,
                tint: store.tint,
                paths: store.items.map(\.url.path)
            )
            store.pinnedShelfID = pin.id
            settings.pinnedShelves.insert(pin, at: 0)
        }
        controller.syncWindowTitle()
    }

    private func syncPinnedShelf(_ controller: ShelfWindowController) {
        guard let pinnedID = controller.store.pinnedShelfID else { return }
        if controller.store.items.isEmpty {
            controller.store.pinnedShelfID = nil
            settings.pinnedShelves.removeAll { $0.id == pinnedID }
            controller.syncWindowTitle()
                return
        }
        guard let index = settings.pinnedShelves.firstIndex(where: { $0.id == pinnedID }) else { return }
        var pinned = settings.pinnedShelves
        pinned[index].name = controller.store.displayTitle
        pinned[index].tint = controller.store.tint
        pinned[index].paths = controller.store.items.map(\.url.path)
        settings.pinnedShelves = pinned
    }

    func restorePinnedShelf(_ shelf: PinnedShelf) {
        restore(pinned: shelf)
    }

    func restoreRecentShelf(_ shelf: RecentShelf) {
        restore(recent: shelf)
    }

    private func restore(pinned: PinnedShelf) {
        let urls = existingURLs(for: pinned.paths)
        guard !urls.isEmpty else {
            showError(
                title: "无法打开固定文件架",
                detail: "固定记录中的文件已被移动或删除。你可以删除这条固定记录后重新固定。",
                window: NSApp.keyWindow
            )
            return
        }
        if urls.count != pinned.paths.count {
            var updated = pinned
            updated.paths = urls.map(\.path)
            if let index = settings.pinnedShelves.firstIndex(where: { $0.id == pinned.id }) {
                var pinnedShelves = settings.pinnedShelves
                pinnedShelves[index] = updated
                settings.pinnedShelves = pinnedShelves
            }
        }
        spawn(
            urls: urls,
            name: pinned.displayName,
            tint: pinned.tint,
            pinnedShelfID: pinned.id
        )
    }

    func clearAllPinnedShelves() {
        settings.pinnedShelves = []
        for controller in shelves where controller.store.pinnedShelfID != nil {
            controller.store.pinnedShelfID = nil
            controller.syncWindowTitle()
        }
    }

    func clearRecentShelves() {
        settings.recentShelves = []
    }

    private func deletePinnedShelf(_ pinned: PinnedShelf) {
        settings.pinnedShelves.removeAll { $0.id == pinned.id }
        for controller in shelves where controller.store.pinnedShelfID == pinned.id {
            controller.store.pinnedShelfID = nil
            controller.syncWindowTitle()
        }
    }

    private func restore(recent: RecentShelf) {
        let urls = existingURLs(for: recent.paths)
        settings.recentShelves.removeAll { $0.id == recent.id }
        guard !urls.isEmpty else {
            showError(
                title: "无法恢复文件架",
                detail: "记录中的文件已被移动或删除。",
                window: NSApp.keyWindow
            )
            return
        }
        spawn(urls: urls, name: recent.name, tint: recent.tint)
    }

    private func removeRecent(_ recent: RecentShelf) {
        settings.recentShelves.removeAll { $0.id == recent.id }
    }

    private func preserveShelvesForRelaunch() {
        for controller in shelves { recordRecentShelf(from: controller) }
    }

    private func recordRecentShelf(from controller: ShelfWindowController) {
        let store = controller.store
        guard !store.items.isEmpty, !store.isPinned else { return }
        let recent = RecentShelf(
            name: store.displayTitle,
            tint: store.tint,
            paths: store.items.map(\.url.path)
        )
        var recents = settings.recentShelves
        recents.insert(recent, at: 0)
        if recents.count > 12 { recents.removeLast(recents.count - 12) }
        settings.recentShelves = recents
    }

    private func existingURLs(for paths: [String]) -> [URL] {
        paths.compactMap { path in
            FileManager.default.fileExists(atPath: path)
                ? URL(fileURLWithPath: path)
                : nil
        }
    }

    // MARK: - Double Command screenshot

    func captureNearestWindowToShelf() {
        guard !isCapturingScreenshot else { return }
        screenRecordingPermission.refresh()
        switch screenRecordingPermission.state {
        case .active:
            break
        case .notGranted:
            screenRecordingPermission.requestAccess()
            if screenRecordingPermission.state != .active {
                showScreenRecordingPermissionAlert()
            }
            return
        case .requiresRelaunch:
            showScreenRecordingPermissionAlert()
            return
        }

        isCapturingScreenshot = true
        Task { @MainActor [weak self] in
            guard let self else { return }
            defer { self.isCapturingScreenshot = false }
            do {
                let capture = try await WindowScreenshotService.captureNearestWindow()
                let url = try WindowScreenshotService.savePNG(
                    capture.image,
                    appName: capture.appName,
                    windowTitle: capture.windowTitle
                )
                let target = self.nearestVisibleShelf(to: NSEvent.mouseLocation)
                    ?? self.spawn(forcePosition: .cursor)
                self.cancelEmptyAutoClose(target)
                target.showExistingAnimated(activating: true)
                NSApp.activate(ignoringOtherApps: true)
                target.store.add(urls: [url])
                if let item = target.store.items.first(where: { $0.url == url }) {
                    target.store.selectedIDs = [item.id]
                }
                if let frame = target.window?.frame {
                    ScreenshotFlyInPresenter.show(
                        image: capture.image,
                        from: capture.frame,
                        to: NSPoint(x: frame.midX, y: frame.midY)
                    )
                }
                self.screenshotSound?.play()
                NSHapticFeedbackManager.defaultPerformer.perform(.generic, performanceTime: .now)
                self.scheduleIdleSnap(target)
            } catch {
                AppDiagnostics.error("window-capture-failed", error: error, category: "Capture")
                self.showError(
                    title: "无法截取窗口",
                    detail: error.localizedDescription,
                    window: NSApp.keyWindow
                )
            }
        }
    }

    private func nearestVisibleShelf(to point: NSPoint) -> ShelfWindowController? {
        let visible = shelves.filter { $0.window?.isVisible == true }
        return visible.min {
            let lhs = $0.window?.frame
            let rhs = $1.window?.frame
            guard let lhs, let rhs else { return false }
            let ldx = lhs.midX - point.x
            let ldy = lhs.midY - point.y
            let rdx = rhs.midX - point.x
            let rdy = rhs.midY - point.y
            return ldx * ldx + ldy * ldy < rdx * rdx + rdy * rdy
        }
    }

    private func showScreenRecordingPermissionAlert() {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "需要屏幕录制权限"
        if screenRecordingPermission.state == .requiresRelaunch {
            alert.informativeText = "系统已记录屏幕录制权限。请退出并重新打开 DropPoint 后再试。"
            alert.addButton(withTitle: "好")
            alert.runModal()
            return
        }
        alert.informativeText = "双 Command 截图需要截取最近的窗口。请在系统设置 › 隐私与安全性 › 屏幕录制中允许 DropPoint。"
        alert.addButton(withTitle: "打开系统设置")
        alert.addButton(withTitle: "稍后")
        if alert.runModal() == .alertFirstButtonReturn {
            screenRecordingPermission.openSystemSettings()
        }
    }

    func showPermissionGuide() {
        if let controller = permissionGuideController {
            controller.show()
            return
        }
        let controller = PermissionGuideWindowController(
            permission: inputMonitoringPermission,
            onAuthorizationCompleted: { [weak self] in self?.settingsWindowController?.close() }
        ) { [weak self] in
            self?.permissionGuideController = nil
        }
        permissionGuideController = controller
        controller.show()
    }

    func showSettings() {
        inputMonitoringPermission.refresh()
        screenRecordingPermission.refresh()
        if let window = settingsWindowController?.window {
            window.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
            return
        }

        let view = SettingsView(
            settings: settings,
            inputMonitoringPermission: inputMonitoringPermission,
            screenRecordingPermission: screenRecordingPermission,
            onDismiss: { [weak self] in self?.settingsWindowController?.window?.close() }
        )
        let window = DropPointSettingsWindow(
            contentRect: NSRect(x: 0, y: 0, width: 920, height: 640),
            styleMask: [.borderless, .resizable],
            backing: .buffered,
            defer: false
        )
        window.title = "DropPoint 设置"
        window.minSize = NSSize(width: 820, height: 560)
        window.isOpaque = false
        window.backgroundColor = .clear
        window.hasShadow = false
        window.isMovableByWindowBackground = true
        let hostingView = NSHostingView(rootView: view)
        hostingView.wantsLayer = true
        hostingView.layer?.backgroundColor = NSColor.clear.cgColor
        hostingView.layer?.cornerRadius = 20
        hostingView.layer?.masksToBounds = true
        window.contentView = hostingView
        window.center()
        window.isReleasedWhenClosed = false
        let controller = NSWindowController(window: window)
        settingsWindowController = controller
        controller.showWindow(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    func snap(_ controller: ShelfWindowController) {
        guard let window = controller.window, let screen = window.screen else { return }
        let dockingArea = ShelfGeometry.dockingArea(in: screen.visibleFrame)
        let origin = ShelfGeometry.snappedOrigin(frame: window.frame, in: dockingArea)
        guard origin != window.frame.origin else { return }
        controller.move(to: origin, duration: 0.16)
    }

    private func snapAfterDrop(_ controller: ShelfWindowController) {
        guard let window = controller.window else { return }
        guard let screen = window.screen ?? targetScreen(for: .cursor) else { return }
        let dockingArea = ShelfGeometry.dockingArea(in: screen.visibleFrame)
        let position: ShelfPosition = settings.snapCorner == .topLeft ? .topLeft : .topRight
        let preferred = ShelfGeometry.origin(
            for: position,
            in: dockingArea,
            cursor: NSEvent.mouseLocation,
            size: window.frame.size
        )
        let origin = ShelfGeometry.nonOverlappingOrigin(
            preferred: preferred,
            size: window.frame.size,
            in: dockingArea,
            occupiedFrames: shelves.compactMap { other in
                guard other !== controller, other.window?.isVisible == true else { return nil }
                return other.window?.frame
            }
        )
        guard origin != window.frame.origin else { return }
        controller.move(to: origin, duration: 0.34)
    }

    private func snapToTopRight(_ controller: ShelfWindowController) {
        guard let window = controller.window, let screen = window.screen else { return }
        let dockingArea = ShelfGeometry.dockingArea(in: screen.visibleFrame)
        let preferred = ShelfGeometry.origin(
            for: .topRight,
            in: dockingArea,
            cursor: NSEvent.mouseLocation,
            size: window.frame.size
        )
        let origin = ShelfGeometry.nonOverlappingOrigin(
            preferred: preferred,
            size: window.frame.size,
            in: dockingArea,
            occupiedFrames: shelves.compactMap { other in
                guard other !== controller, other.window?.isVisible == true else { return nil }
                return other.window?.frame
            }
        )
        controller.move(to: origin, duration: 0.34)
    }

    private func makeShelf(
        name: String = "",
        tint: ShelfTint = .blue,
        pinnedShelfID: UUID? = nil
    ) -> ShelfWindowController {
        let store = ShelfStore()
        store.shelfName = name
        store.tint = tint
        store.pinnedShelfID = pinnedShelfID
        applySettings(to: store)
        let controller = ShelfWindowController(
            store: store,
            alwaysOnTop: settings.alwaysOnTop
        )
        store.onClose = { [weak controller] in controller?.closeAnimated() }
        store.onCollapse = { [weak controller] in controller?.orderOutAnimated() }
        store.onExpansionChanged = { [weak self, weak controller] expanded in
            guard let controller else { return }
            if !expanded {
                self?.quickLookPreviewController.close(ifOwnedBy: controller)
            }
            controller.setExpanded(expanded)
        }
        store.onItemCountChanged = { [weak controller] count in
            controller?.updateExpandedSize(for: count)
        }
        store.onItemsChanged = { [weak self, weak controller] in
            guard let self, let controller else { return }
            self.syncPinnedShelf(controller)
        }
        store.onShelfMetadataChanged = { [weak self, weak controller] in
            guard let self else { return }
            controller?.syncWindowTitle()
            if let controller { self.syncPinnedShelf(controller) }
        }
        store.onPinRequested = { [weak self, weak controller] in
            guard let self, let controller else { return }
            self.togglePin(controller)
        }
        store.onPreviewRequested = { [weak self, weak controller] url in
            guard let self, let controller else { return }
            self.quickLookPreviewController.show(url, for: controller) { [weak controller] in
                controller?.window
            }
        }
        store.onDropTargetActivityChanged = { [weak self, weak controller] in
            guard let self, let controller else { return }
            if controller.store.isDropTargeted || controller.store.showsDragActions {
                self.cancelEmptyAutoClose(controller)
                self.cancelIdleSnap(controller)
            } else {
                self.scheduleEmptyAutoClose(controller)
                self.scheduleIdleSnap(controller)
            }
        }
        store.onDropAccepted = { [weak self, weak controller] in
            guard let self, let controller else { return }
            let identifier = ObjectIdentifier(controller)
            self.cancelEmptyAutoClose(controller)
            self.transientIDs.remove(identifier)
            self.shakeGeneratedIDs.remove(identifier)
        }
        store.onDropFailed = { [weak self, weak controller] message in
            guard let self, let controller else { return }
            self.scheduleEmptyAutoClose(controller)
            AppDiagnostics.record("import-error-presented", category: "Import", fields: ["shelf": controller.store.diagnosticID])
            self.showError(title: "无法接收拖入内容", detail: message, window: controller.window)
        }
        store.onDropSettled = { [weak self, weak controller] in
            guard let self, let controller else { return }
            self.cancelEmptyAutoClose(controller)
            self.scheduleIdleSnap(controller)
            let identifier = ObjectIdentifier(controller)
            self.transientIDs.remove(identifier)
            self.shakeGeneratedIDs.remove(identifier)
            self.schedulePostDropSnap(controller)
        }
        store.onEmptied = { [weak self, weak controller] in
            guard let self, let controller else { return }
            self.scheduleEmptyAutoClose(controller)
        }
        store.onInternalDragStateChanged = { [weak self] began in
            guard let self else { return }
            let wasActive = self.isInternalDragActive
            self.internalDragCount = max(0, self.internalDragCount + (began ? 1 : -1))
            let isActive = self.isInternalDragActive
            if isActive != wasActive {
                self.onInternalDragActivityChanged?(isActive)
            }
        }
        controller.onClosed = { [weak self] controller in self?.remove(controller) }
        controller.isPreviewActive = { [weak self, weak controller] in
            guard let self, let controller else { return false }
            return self.quickLookPreviewController.isShowing(for: controller)
        }
        controller.onWillDismiss = { [weak self] controller in
            guard let self else { return }
            self.clearPasteTarget(controller)
            self.quickLookPreviewController.close(ifOwnedBy: controller)
        }
        controller.onSnapRequested = { [weak self] controller in self?.snap(controller) }
        controller.onImmediateSnapRequested = { [weak self] controller in
            self?.snapAfterDrop(controller)
        }
        controller.onInteraction = { [weak self] controller in
            self?.lastInteractedShelf = controller
            self?.scheduleIdleSnap(controller)
        }
        controller.onHoverChanged = { [weak self] controller, isInside in
            self?.updatePasteTarget(controller, isInside: isInside)
        }
        return controller
    }

    private func updatePasteTarget(_ controller: ShelfWindowController, isInside: Bool) {
        let changed = pasteTargetState.update(ObjectIdentifier(controller), isInside: isInside)
        if changed { onPasteHoverAvailabilityChanged?(pasteTargetState.target != nil) }
    }

    private func clearPasteTarget(_ controller: ShelfWindowController? = nil) {
        guard let target = pasteTargetState.target else { return }
        if let controller, ObjectIdentifier(controller) != target { return }
        if pasteTargetState.update(target, isInside: false) {
            onPasteHoverAvailabilityChanged?(false)
        }
    }

    private func hoveredShelfController() -> ShelfWindowController? {
        guard let target = pasteTargetState.target,
              let controller = shelves.first(where: { ObjectIdentifier($0) == target }),
              controller.window?.isVisible == true,
              controller.window?.frame.contains(NSEvent.mouseLocation) == true else {
            clearPasteTarget()
            return nil
        }
        return controller
    }

    private func applySettings(to store: ShelfStore) {
        store.dragAction = settings.dragAction
        store.doubleClickAction = settings.doubleClickAction
        store.autoCollapseExpanded = settings.autoCollapseExpanded
        store.focusShelfOnShow = settings.focusShelfOnShow
        store.instantActionsEnabled = settings.instantActionsEnabled
        store.showQuickActionBar = settings.showQuickActionBar
        store.hiddenShelfMenuOptions = settings.hiddenShelfMenuOptions
        store.enabledActions = settings.enabledActions
        store.customActions = settings.customActions
    }

    private func remove(_ controller: ShelfWindowController) {
        clearPasteTarget(controller)
        recordRecentShelf(from: controller)
        cancelEmptyAutoClose(controller)
        cancelIdleSnap(controller)
        cancelPostDropSnap(controller)
        let identifier = ObjectIdentifier(controller)
        transientIDs.remove(identifier)
        shakeGeneratedIDs.remove(identifier)
        shelves.removeAll { $0 === controller }
    }

    private func targetScreen(for position: ShelfPosition) -> NSScreen? {
        if position == .cursor {
            let cursor = NSEvent.mouseLocation
            return NSScreen.screens.first(where: { $0.frame.contains(cursor) }) ?? NSScreen.screens.first ?? NSScreen.main
        }
        return NSScreen.screens.first ?? NSScreen.main
    }

    private func cascadedOrigin(from base: NSPoint, in workArea: NSRect) -> NSPoint {
        ShelfGeometry.nonOverlappingOrigin(
            preferred: base,
            in: workArea,
            occupiedFrames: shelves.compactMap(\.window?.frame)
        )
    }

    private func repositionNearCursor() {
        guard let screen = targetScreen(for: .cursor) else { return }
        let base = ShelfGeometry.origin(
            for: .cursor,
            in: screen.visibleFrame,
            cursor: NSEvent.mouseLocation
        )
        let origins = Self.repositionedOrigins(
            base: base,
            in: screen.visibleFrame,
            windowSizes: shelves.map { $0.window?.frame.size ?? ShelfGeometry.compactSize }
        )
        for (controller, point) in zip(shelves, origins) {
            controller.window?.setFrameOrigin(point)
        }
    }

    static func repositionedOrigins(
        base: NSPoint,
        in workArea: NSRect,
        windowSizes: [NSSize]
    ) -> [NSPoint] {
        var occupiedFrames: [NSRect] = []
        return windowSizes.map { size in
            let point = ShelfGeometry.nonOverlappingOrigin(
                preferred: base,
                size: size,
                in: workArea,
                occupiedFrames: occupiedFrames
            )
            occupiedFrames.append(NSRect(origin: point, size: size))
            return point
        }
    }

    #if DEBUG
    func prepareDebugSnapshotContent(paths: [String]) {
        let urls = paths.map { URL(fileURLWithPath: $0) }
        if !urls.isEmpty {
            settings.pinnedShelves = [
                PinnedShelf(name: "项目素材", tint: .orange, paths: urls.map(\.path)),
                PinnedShelf(name: "待发送", tint: .purple, paths: urls.prefix(2).map(\.path)),
            ]
            settings.recentShelves = [
                RecentShelf(name: "设计参考", tint: .green, paths: urls.prefix(3).map(\.path)),
                RecentShelf(name: "周报附件", tint: .blue, paths: urls.suffix(2).map(\.path)),
            ]
            for (index, controller) in shelves.enumerated() where index == 0 {
                if controller.store.items.count > 1, !controller.store.isExpanded,
                   ProcessInfo.processInfo.environment["DROPPOINT_SNAPSHOT_DRAG_OUT"] != "1" {
                    controller.store.toggleExpanded()
                }
                controller.store.renameShelf(to: "灵感收集")
                controller.store.setTint(.pink)
                togglePin(controller)
                if ProcessInfo.processInfo.environment["DROPPOINT_SNAPSHOT_DRAG_OUT"] == "1" {
                    controller.store.isDraggingOut = true
                }
            }
        }
    }

    func writeDebugSnapshots(to directory: URL) {
        NSApp.activate(ignoringOtherApps: true)
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        for (index, controller) in shelves.enumerated() {
            guard let window = controller.window else { continue }
            controller.syncWindowTitle()
            writeSnapshot(
                of: window,
                to: directory.appendingPathComponent("shelf-\(index).png")
            )
        }
        if ProcessInfo.processInfo.environment["DROPPOINT_SNAPSHOT_PERMISSION"] == "1" {
            showPermissionGuide()
            RunLoop.main.run(until: Date().addingTimeInterval(0.25))
            if let window = permissionGuideController?.window {
                writeSnapshot(
                    of: window,
                    to: directory.appendingPathComponent("permission.png")
                )
            }
        }
    }

    private func writeSnapshot(of window: NSWindow, to url: URL) {
        guard let view = window.contentView else { return }
        view.layoutSubtreeIfNeeded()
        view.displayIfNeeded()
        guard let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { return }
        view.cacheDisplay(in: view.bounds, to: rep)
        let result = NSImage(size: NSSize(width: rep.pixelsWide, height: rep.pixelsHigh))
        result.lockFocus()
        let appearance = window.effectiveAppearance
        let isDark = appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        let background = isDark
            ? NSColor(srgbRed: 0.075, green: 0.082, blue: 0.095, alpha: 1)
            : NSColor(srgbRed: 0.965, green: 0.968, blue: 0.975, alpha: 1)
        background.setFill()
        NSRect(x: 0, y: 0, width: rep.pixelsWide, height: rep.pixelsHigh).fill()
        rep.draw(in: NSRect(x: 0, y: 0, width: rep.pixelsWide, height: rep.pixelsHigh))
        result.unlockFocus()
        guard let tiff = result.tiffRepresentation,
              let bitmap = NSBitmapImageRep(data: tiff),
              let data = bitmap.representation(using: .png, properties: [:]) else { return }
        try? data.write(to: url)
    }
    #endif

    private func debugLog(_ message: String) {
        guard settings.debug else { return }
        if let data = (message + "\n").data(using: .utf8) {
            FileHandle.standardError.write(data)
        }
    }

    private func showError(title: String, detail: String, window: NSWindow?) {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = title
        alert.informativeText = detail
        alert.addButton(withTitle: "好")
        if let window { alert.beginSheetModal(for: window) }
        else { alert.runModal() }
    }
}
