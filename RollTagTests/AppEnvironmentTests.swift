import XCTest
@testable import RollTag

final class AppEnvironmentTests: XCTestCase {
    func testDetectsXCTestHost() {
        XCTAssertTrue(AppEnvironment.isRunningTests)
    }

    func testDetectionRules() {
        XCTAssertTrue(AppEnvironment.isRunningTests(environment: ["XCTestConfigurationFilePath": "/x"], hasXCTestCase: false))
        XCTAssertTrue(AppEnvironment.isRunningTests(environment: [:], hasXCTestCase: true))
        XCTAssertFalse(AppEnvironment.isRunningTests(environment: ["HOME": "/Users/x"], hasXCTestCase: false))
    }

    func testTestHostHomeIsNotTheRealHome() {
        let home = AppEnvironment.testHostHomeDirectory().standardizedFileURL.path
        XCTAssertNotEqual(home, FileManager.default.homeDirectoryForCurrentUser.standardizedFileURL.path)
        XCTAssertTrue(home.hasPrefix(FileManager.default.temporaryDirectory.standardizedFileURL.path))
    }
}
