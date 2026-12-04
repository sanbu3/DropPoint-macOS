import Foundation
import XCTest
@testable import DropPoint

final class ApplicationUninstallerTests: XCTestCase {
    func testOnlyInstalledThirdPartyAppAndExactLibraryPathsAreEligible() throws {
        let manager = FileManager.default
        let home = manager.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent(UUID().uuidString)
        defer { try? manager.removeItem(at: home) }
        let url = home.appendingPathComponent("Applications/Test.app")
        let contents = url.appendingPathComponent("Contents")
        try manager.createDirectory(at: contents, withIntermediateDirectories: true)
        let info = contents.appendingPathComponent("Info.plist")
        func writeIdentifier(_ identifier: String) throws {
            try PropertyListSerialization.data(
                fromPropertyList: ["CFBundleIdentifier": identifier, "CFBundlePackageType": "APPL"],
                format: .xml, options: 0
            ).write(to: info)
        }

        try writeIdentifier("com.example.test")
        let application = try XCTUnwrap(InstalledApplication.removable(at: url, home: home))
        XCTAssertNil(InstalledApplication.removable(at: url, home: home.appendingPathComponent("Elsewhere")))
        let library = home.appendingPathComponent("Library")
        let exact = library.appendingPathComponent("Caches/com.example.test")
        let shared = library.appendingPathComponent("Group Containers/com.example.test")
        let similar = library.appendingPathComponent("Caches/com.example.test-other")
        for directory in [exact, shared, similar] {
            try manager.createDirectory(at: directory, withIntermediateDirectories: true)
        }
        try manager.createSymbolicLink(at: library.appendingPathComponent("Caches/com.example.test-link"), withDestinationURL: exact)
        XCTAssertEqual(application.relatedFiles(in: library).map(\.path), [exact.path])
        try manager.removeItem(at: exact)
        try manager.createSymbolicLink(at: exact, withDestinationURL: shared)
        XCTAssertTrue(application.relatedFiles(in: library).isEmpty)

        try writeIdentifier("com.apple.test")
        XCTAssertNil(InstalledApplication.removable(at: url, home: home))
    }
}
