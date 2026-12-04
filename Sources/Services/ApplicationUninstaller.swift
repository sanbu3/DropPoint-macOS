import AppKit

struct InstalledApplication: Equatable, Sendable {
    let url: URL
    let identifier: String
    let fileNumber: UInt64

    static func removable(at url: URL, home: URL = FileManager.default.homeDirectoryForCurrentUser) -> Self? {
        let path = url.standardizedFileURL
        let roots = ["/Applications", home.appendingPathComponent("Applications").path]
        guard url.isFileURL, path.pathExtension.lowercased() == "app",
              roots.contains(where: { path.path.hasPrefix($0 + "/") }),
              path.deletingLastPathComponent().pathComponents.allSatisfy({ !$0.lowercased().hasSuffix(".app") }),
              path.resolvingSymlinksInPath().path == path.path,
              let directory = try? path.resourceValues(forKeys: [.isDirectoryKey, .isUserImmutableKey]),
              directory.isDirectory == true, directory.isUserImmutable != true,
              FileManager.default.isWritableFile(atPath: path.deletingLastPathComponent().path),
              let attributes = try? FileManager.default.attributesOfItem(atPath: path.path),
              let fileNumber = (attributes[.systemFileNumber] as? NSNumber)?.uint64Value,
              let data = try? Data(contentsOf: path.appendingPathComponent("Contents/Info.plist")),
              let info = (try? PropertyListSerialization.propertyList(from: data, format: nil)) as? [String: Any],
              info["CFBundlePackageType"] as? String == "APPL",
              let identifier = info["CFBundleIdentifier"] as? String,
              identifier.range(of: #"^[A-Za-z0-9-]+(\.[A-Za-z0-9-]+)+$"#, options: .regularExpression) != nil,
              !identifier.hasPrefix("com.apple."),
              identifier != Bundle.main.bundleIdentifier else { return nil }
        return Self(url: path, identifier: identifier, fileNumber: fileNumber)
    }

    func relatedFiles(in library: URL = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library")) -> [URL] {
        let paths = [
            "Application Support/\(identifier)",
            "Caches/\(identifier)",
            "Preferences/\(identifier).plist",
            "Saved Application State/\(identifier).savedState",
            "Containers/\(identifier)",
            "Application Scripts/\(identifier)",
            "HTTPStorages/\(identifier)",
            "HTTPStorages/\(identifier).binarycookies",
            "WebKit/\(identifier)",
            "Logs/\(identifier)",
            "LaunchAgents/\(identifier).plist"
        ]
        return paths.map { library.appendingPathComponent($0).standardizedFileURL }.filter {
            $0.resolvingSymlinksInPath().path == $0.path && FileManager.default.fileExists(atPath: $0.path)
        }
    }

    @MainActor var isRunning: Bool {
        NSRunningApplication.runningApplications(withBundleIdentifier: identifier).contains { !$0.isTerminated }
    }
}

@MainActor
enum ApplicationUninstaller {
    private static var active = false

    static func review(_ url: URL, onRecycled: @escaping (Set<String>) -> Void) async {
        guard !active else { return }
        active = true
        defer { active = false }
        guard let application = InstalledApplication.removable(at: url), !application.isRunning else {
            showMessage("当前无法卸载此应用", detail: "请确认应用仍安装在「应用程序」文件夹中，并先退出应用。")
            return
        }

        let candidates = await Task.detached(priority: .utility) { application.relatedFiles() }.value
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "卸载「\(url.deletingPathExtension().lastPathComponent)」？"
        alert.informativeText = candidates.isEmpty
            ? "应用程序将移到废纸篓。当前没有找到可供选择的关联文件。"
            : "应用程序将移到废纸篓。可勾选一并移除的关联文件，容器可能含有应用数据。"
        let cancel = alert.addButton(withTitle: "取消")
        cancel.keyEquivalent = "\r"
        let confirm = alert.addButton(withTitle: "移到废纸篓")
        confirm.keyEquivalent = ""

        let checks = candidates.map { candidate in
            let title = candidate.path.replacingOccurrences(of: NSHomeDirectory() + "/", with: "~/", options: .anchored)
            let button = NSButton(checkboxWithTitle: title, target: nil, action: nil)
            button.toolTip = candidate.path
            return button
        }
        if !checks.isEmpty {
            let stack = NSStackView(views: checks)
            stack.orientation = .vertical
            stack.alignment = .leading
            stack.spacing = 8
            let scroll = NSScrollView(frame: NSRect(x: 0, y: 0, width: 480, height: min(180, stack.fittingSize.height)))
            scroll.hasVerticalScroller = true
            scroll.hasHorizontalScroller = true
            stack.frame = NSRect(origin: .zero, size: stack.fittingSize)
            scroll.documentView = stack
            alert.accessoryView = scroll
        }

        NSApp.activate(ignoringOtherApps: true)
        guard alert.runModal() == .alertSecondButtonReturn else { return }
        guard InstalledApplication.removable(at: url) == application, !application.isRunning else {
            showMessage("应用状态已改变", detail: "请确认应用仍在原位置并已退出，然后重新打开卸载菜单。")
            return
        }
        let selected = zip(candidates, checks).compactMap { $0.1.state == .on ? $0.0 : nil }
        let recycledApp = await recycle([application.url])
        guard recycledApp.contains(application.url.path) else {
            showMessage("无法将应用移到废纸篓", detail: application.url.path)
            return
        }
        let current = await Task.detached(priority: .utility) { Set(application.relatedFiles()) }.value
        let recyclable = selected.filter(current.contains)
        let recycledFiles = recyclable.isEmpty ? [] : await recycle(recyclable)
        onRecycled(recycledApp.union(recycledFiles))
        let remaining = selected.filter { !recycledFiles.contains($0.path) && FileManager.default.fileExists(atPath: $0.path) }
        if !remaining.isEmpty {
            showMessage("部分关联文件未移除", detail: remaining.map(\.path).joined(separator: "\n"))
        }
    }

    private static func recycle(_ urls: [URL]) async -> Set<String> {
        await withCheckedContinuation { continuation in
            NSWorkspace.shared.recycle(urls) { succeeded, _ in
                continuation.resume(returning: Set(succeeded.keys.map { $0.standardizedFileURL.path }))
            }
        }
    }

    private static func showMessage(_ title: String, detail: String) {
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = detail
        NSApp.activate(ignoringOtherApps: true)
        alert.runModal()
    }
}
