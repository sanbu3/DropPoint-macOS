import AppKit
import XCTest
@testable import DropPoint

@MainActor
final class ReleaseRegressionTests: XCTestCase {
    func testKeepEmptyShelvesCancelsPendingCloseAndPreventsReplacement() async throws {
        let suite = "droppoint-empty-shelf-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let settings = AppSettings(defaults: defaults)
        settings.emptyShelfTimeout = 0.1
        let manager = ShelfWindowManager(
            settings: settings,
            inputMonitoringPermission: InputMonitoringPermissionService(),
            screenRecordingPermission: ScreenRecordingPermissionService()
        )
        settings.onChange = { [weak manager] in manager?.updateInteractions() }

        let existing = manager.spawn()
        defer { existing.close() }
        var draft = SettingsDraft(settings)
        draft.keepsEmptyShelvesOpen = true
        settings.apply(draft)
        let transient = manager.spawn(transient: true)
        defer { transient.close() }
        try await Task.sleep(for: .milliseconds(450))
        XCTAssertFalse(existing.store.isClosed)
        XCTAssertFalse(transient.store.isClosed)

        existing.close()
        XCTAssertTrue(existing.store.isClosed)
        draft.keepsEmptyShelvesOpen = false
        settings.apply(draft)
        try await Task.sleep(for: .milliseconds(450))
        XCTAssertTrue(transient.store.isClosed)
    }

    func testZeroTimeoutMigratesToKeepEmptyShelvesOpen() throws {
        let suite = "droppoint-empty-shelf-upgrade-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(0, forKey: "emptyShelfTimeout")
        let settings = AppSettings(defaults: defaults)
        XCTAssertTrue(settings.keepsEmptyShelvesOpen)
        XCTAssertNil(settings.emptyAutoCloseDelay)

        var draft = SettingsDraft(settings)
        draft.emptyShelfTimeout = 12
        settings.apply(draft)
        let reloaded = AppSettings(defaults: defaults)
        XCTAssertTrue(reloaded.keepsEmptyShelvesOpen)
        reloaded.keepsEmptyShelvesOpen = false
        XCTAssertEqual(reloaded.emptyAutoCloseDelay, 12)
    }

    func testReleasingLeftCommandDoesNotLeaveAPhantomChord() throws {
        let monitor = ModifierPairMonitor()
        var triggers = 0
        monitor.onTrigger = { _ in triggers += 1 }
        let start = Date(timeIntervalSince1970: 100)
        func send(_ keyCode: UInt16, _ rawFlags: UInt, _ time: TimeInterval) throws {
            let event = try XCTUnwrap(NSEvent.keyEvent(
                with: .flagsChanged, location: .zero, modifierFlags: .init(rawValue: rawFlags),
                timestamp: time, windowNumber: 0, context: nil,
                characters: "", charactersIgnoringModifiers: "", isARepeat: false, keyCode: keyCode
            ))
            monitor.handle(event, timestamp: start.addingTimeInterval(time))
        }
        let command = NSEvent.ModifierFlags.command.rawValue
        try send(55, command | 0x08, 0)      // Left down.
        try send(54, command | 0x08 | 0x10, 0.1) // Both down.
        XCTAssertEqual(triggers, 1)
        try send(55, command | 0x10, 0.2)   // Left released while right remains down.
        try send(54, 0, 0.3)               // Right released.
        try send(54, command | 0x10, 2)     // Right alone must not capture.
        XCTAssertEqual(triggers, 1)
    }

    func testTwoCapturesOfSameWindowInSameSecondKeepBothImages() throws {
        let bitmap = try XCTUnwrap(NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: 2, pixelsHigh: 2,
            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
            colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0
        ))
        let image = try XCTUnwrap(bitmap.cgImage)
        var files: [URL] = []
        defer { Set(files).forEach { try? FileManager.default.removeItem(at: $0) } }
        let title = "DropPoint-regression-\(UUID().uuidString)"
        for _ in 0..<2 {
            files.append(try WindowScreenshotService.savePNG(
                image, appName: "Fixture", windowTitle: title,
                timestamp: Date(timeIntervalSince1970: 1234)
            ))
        }
        XCTAssertNotEqual(files[0], files[1], "Captures must not overwrite an earlier shelf reference")
        XCTAssertTrue(files.allSatisfy { FileManager.default.fileExists(atPath: $0.path) })
    }

    func testUpgradePreservesExplicitDockAndLaunchPreferences() throws {
        let suite = "droppoint-upgrade-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(false, forKey: "showInDock")
        defaults.set(false, forKey: "spawnOnLaunch")
        let first = AppSettings(defaults: defaults)
        XCTAssertFalse(first.showInDock)
        XCTAssertFalse(first.spawnOnLaunch)
        let second = AppSettings(defaults: defaults)
        XCTAssertFalse(second.showInDock)
        XCTAssertFalse(second.spawnOnLaunch)
    }
    func testRelaunchHelperWaitsForOldProcessAndPreservesLiteralPaths() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let marker = directory.appendingPathComponent("App with spaces ' $ literal.app")
        let opener = directory.appendingPathComponent("test opener")
        try "#!/bin/sh\n/usr/bin/touch \"$2\"\n".write(to: opener, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: opener.path)
        let oldProcess = Process()
        oldProcess.executableURL = URL(fileURLWithPath: "/bin/sleep")
        oldProcess.arguments = ["0.3"]
        try oldProcess.run()
        let helper = AppRelaunchService.makeHelper(
            waitingFor: oldProcess.processIdentifier, applicationURL: marker, openerURL: opener
        )
        try helper.run()
        XCTAssertFalse(FileManager.default.fileExists(atPath: marker.path))
        oldProcess.waitUntilExit()
        helper.waitUntilExit()
        XCTAssertEqual(helper.terminationStatus, 0)
        XCTAssertTrue(FileManager.default.fileExists(atPath: marker.path))
    }

}


@MainActor
final class MarqueeFileNameTests: XCTestCase {
    func testTravelOnlyExistsWhenTheNameOverflowsAndMovesSeamlessly() throws {
        XCTAssertNil(MarqueeMotion.travel(forTextWidth: 80, availableWidth: 81))
        XCTAssertNil(MarqueeMotion.travel(forTextWidth: 83, availableWidth: 81))
        let travel = try XCTUnwrap(MarqueeMotion.travel(forTextWidth: 200, availableWidth: 81))
        XCTAssertEqual(travel, 224, accuracy: 0.001) // one text width plus the gap
        let duration = MarqueeMotion.duration(forTravel: travel)
        XCTAssertGreaterThan(duration, 0)
        // Constant speed: twice the distance takes twice as long, so the
        // two-copy strip can loop without any pause or rewind.
        XCTAssertEqual(MarqueeMotion.duration(forTravel: travel * 2), duration * 2, accuracy: 0.001)
    }

    func testLabelShowsTheFullNameAndStaysClickThrough() throws {
        let view = MarqueeLabelHostView()
        view.configure(text: "截屏 2026-12-04 19.39.12 这是一个很长的截图文件名.png",
                       width: 81, color: .labelColor, reduceMotion: false)
        XCTAssertNil(view.hitTest(NSPoint(x: 4, y: 4)),
                     "the scroll label must not intercept shelf clicks")
        let strip = try XCTUnwrap(view.subviews.first)
        let label = try XCTUnwrap(strip.subviews.first as? NSTextField)
        XCTAssertEqual(label.stringValue, "截屏 2026-12-04 19.39.12 这是一个很长的截图文件名.png")
    }
}

@MainActor
final class ShelfItemRenameTests: XCTestCase {
    private static let png = Data(base64Encoded:
        "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mP8z8BQDwAEhQGAhKmMIQAAAABJRU5ErkJggg=="
    )!

    private func makeStore() throws -> (store: ShelfStore, dir: URL, item: ShelfItem) {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("droppoint-rename-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let url = dir.appendingPathComponent("old.png")
        try Self.png.write(to: url)
        let store = ShelfStore()
        let item = try XCTUnwrap(ShelfItem.make(url: url))
        store.items = [item]
        return (store, dir, item)
    }

    func testRenameMovesTheOriginalFileAndUpdatesTheItem() throws {
        let (store, dir, item) = try makeStore()
        defer { try? FileManager.default.removeItem(at: dir) }
        let renamed = try store.rename(item, to: "new.png")
        XCTAssertFalse(FileManager.default.fileExists(atPath: item.url.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: dir.appendingPathComponent("new.png").path))
        XCTAssertEqual(renamed.name, "new.png")
        XCTAssertEqual(store.items.map(\.name), ["new.png"])
        XCTAssertEqual(store.selectedIDs, [renamed.id])
    }

    func testRenameRejectsExistingNameAndPathSeparators() throws {
        let (store, dir, item) = try makeStore()
        defer { try? FileManager.default.removeItem(at: dir) }
        try Data().write(to: dir.appendingPathComponent("taken.png"))
        XCTAssertThrowsError(try store.rename(item, to: "taken.png")) { error in
            guard case ShelfItemRenameError.alreadyExists = error else {
                return XCTFail("unexpected error: \(error)")
            }
        }
        XCTAssertThrowsError(try store.rename(item, to: "bad/name.png")) { error in
            guard case ShelfItemRenameError.containsSlash = error else {
                return XCTFail("unexpected error: \(error)")
            }
        }
        XCTAssertTrue(FileManager.default.fileExists(atPath: item.url.path))
    }
}

@MainActor
final class FileTypeLabelSettingTests: XCTestCase {
    func testFileTypeLabelIsHiddenByDefaultAndPersistsWhenEnabled() throws {
        let suite = "droppoint-file-type-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let settings = AppSettings(defaults: defaults)
        XCTAssertFalse(settings.showsFileTypeLabel)
        XCTAssertFalse(ShelfStore().showsFileTypeLabel)

        var draft = SettingsDraft(settings)
        draft.showsFileTypeLabel = true
        settings.apply(draft)
        XCTAssertTrue(settings.showsFileTypeLabel)
        XCTAssertTrue(AppSettings(defaults: defaults).showsFileTypeLabel)
    }
}
