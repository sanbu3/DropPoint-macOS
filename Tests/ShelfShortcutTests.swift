import AppKit
import Carbon.HIToolbox
import IOKit.hidsystem
import XCTest
@testable import DropPoint

@MainActor
final class ShelfShortcutTests: XCTestCase {
    func testRecordsModifiedKeyAndRestoresItFromPreferences() throws {
        let event = try XCTUnwrap(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: [.control, .option],
            timestamp: 0, windowNumber: 0, context: nil,
            characters: "k", charactersIgnoringModifiers: "k",
            isARepeat: false, keyCode: UInt16(kVK_ANSI_K)
        ))
        let shortcut = try XCTUnwrap(ShelfShortcut(event: event))
        XCTAssertEqual(shortcut.label, "⌃⌥K")
        XCTAssertEqual(shortcut.modifiers, UInt32(controlKey | optionKey))
        XCTAssertFalse(shortcut.conflictsWithApp)
        let defaults = try XCTUnwrap(UserDefaults(suiteName: UUID().uuidString))
        let settings = AppSettings(defaults: defaults)
        XCTAssertEqual(settings.shelfShortcut, .standard)
        XCTAssertNil(settings.screenshotShortcut)
        settings.shelfShortcut = shortcut
        settings.screenshotShortcut = shortcut
        XCTAssertEqual(AppSettings(defaults: defaults).shelfShortcut, shortcut)
        XCTAssertEqual(AppSettings(defaults: defaults).screenshotShortcut, shortcut)
        settings.screenshotShortcut = nil
        XCTAssertNil(AppSettings(defaults: defaults).screenshotShortcut)
        XCTAssertTrue(shortcut.matches(.init(keyCode: shortcut.keyCode, modifiers: shortcut.modifiers, label: "localized")))
    }

    func testLeftAndRightOptionRecordAsOnePersistedShortcut() throws {
        let monitor = ModifierPairMonitor()
        var recorded: [ShelfShortcut] = []
        monitor.onTrigger = { recorded.append(ShelfShortcut(pair: $0)) }
        let flags = NSEvent.ModifierFlags.option.rawValue
        let left = UInt(NX_DEVICELALTKEYMASK)
        let right = UInt(NX_DEVICERALTKEYMASK)
        let start = Date(timeIntervalSince1970: 100)
        func send(_ keyCode: Int, _ rawFlags: UInt, at time: TimeInterval) throws {
            let event = try XCTUnwrap(NSEvent.keyEvent(
                with: .flagsChanged, location: .zero, modifierFlags: .init(rawValue: rawFlags),
                timestamp: time, windowNumber: 0, context: nil,
                characters: "", charactersIgnoringModifiers: "", isARepeat: false, keyCode: UInt16(keyCode)
            ))
            monitor.handle(event, timestamp: start.addingTimeInterval(time))
        }

        try send(kVK_Option, flags | left, at: 0)
        XCTAssertTrue(recorded.isEmpty)
        try send(kVK_RightOption, flags | left | right, at: 0.1)
        try send(kVK_RightOption, flags | left | right, at: 1.1)
        try send(kVK_Option, flags | right, at: 1.2)
        try send(kVK_RightOption, 0, at: 1.3)
        let pair = ShelfShortcut(pair: .option)
        XCTAssertEqual(recorded, [pair])
        let stored = try JSONEncoder().encode(pair)
        XCTAssertEqual(try JSONDecoder().decode(ShelfShortcut.self, from: stored), pair)
        XCTAssertFalse(pair.matches(ShelfShortcut(pair: .command)))

        let legacy = Data(#"{"keyCode":48,"modifiers":512,"label":"⇧Tab"}"#.utf8)
        XCTAssertEqual(try JSONDecoder().decode(ShelfShortcut.self, from: legacy), .standard)
    }

    func testCommandPairCanBeAssignedToShelfWithoutFallbackCapture() throws {
        let defaults = try XCTUnwrap(UserDefaults(suiteName: UUID().uuidString))
        let settings = AppSettings(defaults: defaults)
        XCTAssertEqual(settings.effectiveScreenshotShortcut, ShelfShortcut(pair: .command))
        settings.shelfShortcut = ShelfShortcut(pair: .command)
        XCTAssertNil(settings.effectiveScreenshotShortcut)
        settings.screenshotShortcut = ShelfShortcut(pair: .option)
        XCTAssertEqual(settings.effectiveScreenshotShortcut, ShelfShortcut(pair: .option))
    }

    func testZIPArtworkIsBundledAndPlayable() throws {
        let artwork = try XCTUnwrap(ShelfArtworkPlayer.artwork(named: "ZIP File Icon"))
        XCTAssertGreaterThan(artwork.frames.count, 10)
        XCTAssertEqual(artwork.duration, 1.3, accuracy: 0.03)
    }
}
