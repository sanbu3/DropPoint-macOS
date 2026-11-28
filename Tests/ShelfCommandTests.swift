import AppKit
import XCTest
@testable import DropPoint

@MainActor
final class ShelfCommandTests: XCTestCase {
    func testNewAndActiveCommandsShareShelfItemsAndReportPerPathResults() throws {
        let manager = try makeManager()
        defer { manager.closeAll() }
        let first = item("中文 #1.txt")
        let second = item("second.txt")
        let missing = "/tmp/missing.txt"

        XCTAssertNotNil(manager.addFromCommand([(first.id, first)], to: .active).error)
        XCTAssertEqual(manager.addFromCommand([(missing, nil)], to: .new).items.map(\.status), [.unavailable])
        XCTAssertFalse(manager.hasShelves)

        let created = manager.addFromCommand([(first.id, first), (first.id, first), (missing, nil)], to: .new)
        XCTAssertEqual(created.items.map(\.status), [.added, .duplicate, .unavailable])
        XCTAssertEqual(created.shelf, "文件架")

        let appended = manager.addFromCommand([(first.id, first), (second.id, second)], to: .active)
        XCTAssertEqual(appended.items.map(\.status), [.duplicate, .added])
    }

    func testNamedCommandRejectsAmbiguityAndUsesTheExplicitShelfName() throws {
        let manager = try makeManager()
        defer { manager.closeAll() }
        let destination = manager.spawn(name: "科研资料")
        let other = manager.spawn(name: "其他")
        let file = item("experiment.txt")

        XCTAssertNotNil(manager.addFromCommand([(file.id, file)], to: .named("文件架")).error)
        XCTAssertEqual(manager.addFromCommand([(file.id, file)], to: .named("科研资料")).items.map(\.status), [.added])
        XCTAssertEqual(destination.store.items.map(\.id), [file.id])
        XCTAssertTrue(other.store.items.isEmpty)

        other.store.renameShelf(to: "科研资料")
        XCTAssertNotNil(manager.addFromCommand([(file.id, file)], to: .named("科研资料")).error)
        XCTAssertTrue(other.store.items.isEmpty)
    }

    func testRequestWritesActualImportResultsAndCannotBeReplayed() async throws {
        let manager = try makeManager()
        defer { manager.closeAll() }
        let id = UUID()
        let address = try XCTUnwrap(URL(string: "droppoint-local-command://shelf-command/\(id)"))
        XCTAssertEqual(ShelfCommand.requestID(from: address), id)
        let directory = try ShelfCommand.requestDirectory(id)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appendingPathComponent("带 空格#.txt")
        let missing = directory.appendingPathComponent("missing.txt")
        try Data("contents".utf8).write(to: file)
        let request = ShelfCommand.Request(
            target: .new,
            paths: [file.path, missing.path],
            deadline: ProcessInfo.processInfo.systemUptime + 10
        )
        try JSONEncoder().encode(request).write(to: directory.appendingPathComponent("request.json"))

        await ShelfCommand.receive(id, using: manager)
        let replyURL = directory.appendingPathComponent("response.json")
        let reply = try JSONDecoder().decode(ShelfCommand.Response.self, from: Data(contentsOf: replyURL))
        XCTAssertEqual(reply.items.map(\.path), request.paths)
        XCTAssertEqual(reply.items.map(\.status), [.added, .unavailable])
        try FileManager.default.removeItem(at: replyURL)
        await ShelfCommand.receive(id, using: manager)
        XCTAssertFalse(FileManager.default.fileExists(atPath: replyURL.path))
    }

    private func makeManager() throws -> ShelfWindowManager {
        let defaults = try XCTUnwrap(UserDefaults(suiteName: "ShelfCommandTests.\(UUID())"))
        return ShelfWindowManager(
            settings: AppSettings(defaults: defaults),
            inputMonitoringPermission: InputMonitoringPermissionService(),
            screenRecordingPermission: ScreenRecordingPermissionService()
        )
    }

    private func item(_ name: String) -> ShelfItem {
        ShelfItem(url: URL(fileURLWithPath: "/tmp/\(name)"), image: NSImage(size: NSSize(width: 76, height: 76)), isThumbnail: false)
    }
}
