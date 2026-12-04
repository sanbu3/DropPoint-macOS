import AppKit
import CoreGraphics
import Observation

@MainActor
@Observable
final class ScreenRecordingPermissionService {
    typealias State = SystemPermissionState

    var onWillRelaunch: (() -> Void)?
    @ObservationIgnored private var didRequestAccess = false

    @ObservationIgnored private let preflight: () -> Bool
    private let wasGrantedAtLaunch: Bool
    private(set) var state: State {
        didSet {
            if oldValue != state { AppDiagnostics.record("screen-recording-state", category: "Permission", fields: ["state": String(describing: state)]) }
        }
    }

    init(preflight: @escaping () -> Bool = { CGPreflightScreenCaptureAccess() }) {
        self.preflight = preflight
        let granted = preflight()
        wasGrantedAtLaunch = granted
        state = granted ? .active : .notGranted
    }

    func refresh() {
        guard preflight() else {
            state = .notGranted
            return
        }
        state = wasGrantedAtLaunch ? .active : .requiresRelaunch
    }

    private func requestAccess() {
        guard !didRequestAccess else {
            openSystemSettings()
            return
        }
        didRequestAccess = true
        _ = CGRequestScreenCaptureAccess()
        refresh()
    }

    func openSystemSettings() {
        let candidates = [
            "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture",
            "x-apple.systempreferences:com.apple.settings.PrivacySecurity.extension?Privacy_ScreenCapture",
        ]
        for value in candidates {
            if let url = URL(string: value), NSWorkspace.shared.open(url) { return }
        }
        NSWorkspace.shared.open(URL(fileURLWithPath: "/System/Applications/System Settings.app"))
    }

    func performPrimaryAction() {
        refresh()
        switch state {
        case .notGranted: requestAccess()
        case .requiresRelaunch: relaunch()
        case .active: openSystemSettings()
        }
    }

    func relaunch() {
        AppRelaunchService.relaunch { onWillRelaunch?() }
    }

    var detail: String {
        switch state {
        case .notGranted:
            "启用屏幕录制后，可用双 Command 截取最近的窗口。未授权时，截图快捷键暂停，文件上架仍可使用。"
        case .requiresRelaunch:
            "系统已记录权限。重新启动 DropPoint 后才能截取窗口。"
        case .active:
            "双 Command 可以截取最近的窗口并放入文件架。"
        }
    }

    var buttonTitle: String {
        switch state {
        case .notGranted: "授权…"
        case .requiresRelaunch: "重新启动"
        case .active: "管理…"
        }
    }
}
