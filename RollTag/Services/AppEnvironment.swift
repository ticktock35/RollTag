import Foundation

enum AppEnvironment {
    /// True when the app is only hosting XCTest. Then it must not read the user's preferences, watch volumes,
    /// or scan / write any real warehouse.
    static var isRunningTests: Bool {
        isRunningTests(environment: ProcessInfo.processInfo.environment, hasXCTestCase: NSClassFromString("XCTestCase") != nil)
    }

    static func isRunningTests(environment: [String: String], hasXCTestCase: Bool) -> Bool {
        environment["XCTestConfigurationFilePath"] != nil
            || environment["XCTestBundlePath"] != nil
            || environment["XCTestSessionIdentifier"] != nil
            || hasXCTestCase
    }

    /// Throwaway home for the preference store while hosting tests, so nothing under the real `~` is touched.
    static func testHostHomeDirectory() -> URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent("RollTag-TestHost-\(ProcessInfo.processInfo.processIdentifier)", isDirectory: true)
    }
}
