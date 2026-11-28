import AppKit
import XCTest
@testable import DropPoint

@MainActor
final class DragLifecycleTests: XCTestCase {
    func testDragCannotStartWithoutMouseDown() {
        var gesture = DragOutGestureState()
        XCTAssertFalse(gesture.claimDragStart())
        gesture.mouseDown()
        gesture.mouseUp()
        XCTAssertFalse(gesture.claimDragStart())
    }

    func testDragPreviewUsesOneImageInShelfCoordinatesAndPublishesAllFiles() throws {
        let container = NSView(frame: NSRect(x: 0, y: 0, width: 400, height: 300))
        let shelf = NSView(frame: NSRect(x: 80, y: 45, width: 250, height: 180))
        container.addSubview(shelf)
        let image = NSImage(size: NSSize(width: 76, height: 76))
        let files = ["first.txt", "second.txt"].map {
            ShelfItem(url: URL(fileURLWithPath: "/tmp/\($0)"), image: image, isThumbnail: false)
        }

        let draggingItems = DragPassThroughNSView.makeDraggingItems(files, anchoredAt: NSPoint(x: 135, y: 105), in: shelf)

        XCTAssertEqual(draggingItems.compactMap { $0.item as? URL }, files.map(\.url))
        XCTAssertEqual(draggingItems.first?.draggingFrame, NSRect(x: 17, y: 22, width: 76, height: 76))
        for item in draggingItems {
            XCTAssertGreaterThan(item.draggingFrame.width, 0, "AppKit rejects zero-sized items when starting a session")
            XCTAssertGreaterThan(item.draggingFrame.height, 0)
        }
        let hiddenComponent = try XCTUnwrap(draggingItems.last?.imageComponentsProvider?().first)
        XCTAssertEqual((hiddenComponent.contents as? NSImage)?.size, NSSize(width: 1, height: 1))
        let component = try XCTUnwrap(draggingItems.first?.imageComponentsProvider?().first)
        XCTAssertEqual(component.frame, NSRect(x: 0, y: 0, width: 76, height: 76))
        XCTAssertTrue(component.contents as? NSImage === image)
    }

    func testDragWritersRoundTripFileURLsWithoutAdvertisingPromises() throws {
        let urls = ["first file.txt", "中文 #%.png"].map {
            FileManager.default.temporaryDirectory.appendingPathComponent($0)
        }
        let files = urls.map { ShelfItem(url: $0, image: NSImage(size: NSSize(width: 76, height: 76)), isThumbnail: false) }
        let items = DragPassThroughNSView.makeDraggingItems(files, anchoredAt: .zero, in: NSView())
        let pasteboard = NSPasteboard.withUniqueName()
        defer { pasteboard.releaseGlobally() }
        let writers = try items.map { try XCTUnwrap($0.item as? NSURL) }
        XCTAssertTrue(pasteboard.writeObjects(writers))
        XCTAssertEqual(pasteboard.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL], urls)
        XCTAssertFalse(pasteboard.canReadObject(forClasses: [NSFilePromiseReceiver.self]))
    }

    func testClosingStoreBalancesActiveDragExactlyOnce() {
        let store = ShelfStore()
        var transitions: [Bool] = []
        store.onInternalDragStateChanged = { transitions.append($0) }
        store.add(urls: [URL(fileURLWithPath: #filePath)])
        store.beginInternalDrag()
        store.cancelPendingWork()
        store.cancelPendingWork()
        store.finishInternalDrag(operation: .move, keepOpen: false)
        XCTAssertEqual(transitions, [true, false])
        XCTAssertFalse(store.isDraggingOut)
        XCTAssertEqual(store.items.count, 1, "a late drag completion must not mutate a closed shelf")
    }

    func testClosedShelfRejectsPasteboardBeforeAcceptingIt() {
        let store = ShelfStore()
        store.cancelPendingWork()
        var accepted = false
        store.onDropAccepted = { accepted = true }
        let destination = DragPassThroughNSView()
        destination.dropStore = store
        let pasteboard = NSPasteboard.withUniqueName()
        defer { pasteboard.releaseGlobally() }
        pasteboard.writeObjects([URL(fileURLWithPath: #filePath) as NSURL])
        XCTAssertFalse(destination.acceptExternalPasteboard(pasteboard))
        XCTAssertFalse(accepted)
    }

    func testClosedWindowCannotBeShownAgain() {
        let controller = ShelfWindowController(store: ShelfStore(), alwaysOnTop: false)
        controller.show(at: .zero, activating: false)
        controller.close()
        controller.showExistingAnimated(activating: false)
        XCTAssertFalse(controller.window?.isVisible ?? false)
    }

    func testCloseWaitsForDragCompletion() async throws {
        let store = ShelfStore()
        let controller = ShelfWindowController(store: store, alwaysOnTop: false)
        var closedCount = 0
        controller.onClosed = { _ in closedCount += 1 }
        controller.show(at: .zero, activating: false)
        store.add(urls: [URL(fileURLWithPath: #filePath)])
        store.beginInternalDrag()
        controller.close()
        XCTAssertEqual(closedCount, 0, "keep the AppKit drag source alive until the session ends")
        XCTAssertFalse(store.isClosed)
        store.finishInternalDrag(operation: .copy, keepOpen: false)
        try await Task.sleep(for: .milliseconds(350))
        XCTAssertEqual(closedCount, 1)
        XCTAssertTrue(store.isClosed)
        XCTAssertFalse(controller.window?.isVisible ?? false)
    }

    func testCloseDuringHideStillClosesTheWindow() async throws {
        let controller = ShelfWindowController(store: ShelfStore(), alwaysOnTop: false)
        controller.show(at: .zero, activating: false)
        controller.orderOutAnimated()
        controller.closeAnimated()
        try await Task.sleep(for: .milliseconds(400))
        XCTAssertTrue(controller.store.isClosed)
    }

    func testShowingDuringCloseDoesNotResurrectTheShelf() async throws {
        let controller = ShelfWindowController(store: ShelfStore(), alwaysOnTop: false)
        controller.show(at: .zero, activating: false)
        controller.closeAnimated()
        controller.showExistingAnimated(activating: false)
        try await Task.sleep(for: .milliseconds(400))
        XCTAssertTrue(controller.store.isClosed)
        XCTAssertFalse(controller.window?.isVisible ?? false)
    }

    func testFailedImportCannotPresentAnAlertAfterClosing() async throws {
        let store = ShelfStore()
        let failure = expectation(description: "closed shelf ignores failed import")
        failure.isInverted = true
        store.onDropFailed = { _ in failure.fulfill() }
        let destination = DragPassThroughNSView()
        destination.dropStore = store
        let pasteboard = NSPasteboard.withUniqueName()
        defer { pasteboard.releaseGlobally() }
        pasteboard.writeObjects([FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString) as NSURL])
        XCTAssertTrue(destination.acceptExternalPasteboard(pasteboard))
        store.cancelPendingWork()
        await fulfillment(of: [failure], timeout: 0.5)
        XCTAssertTrue(store.items.isEmpty)
    }
}
