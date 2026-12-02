import Foundation
@testable import ChrupioCore
import XCTest

final class ClosedAppsTests: XCTestCase {
    private let own = ClosedApps.App(pid: 42, bundleID: "example.chrupio", name: "Chrupio", path: "/Applications/Chrupio.app")

    private func check(_ bundleID: String?, name: String? = nil, path: String? = nil) -> ClosedApps {
        ClosedApps.check([own, ClosedApps.App(pid: 50, bundleID: bundleID, name: name, path: path)], ownPID: 42)
    }

    func testEverySupportedBrowserAndItsOtherVersionsCountAsOpen() {
        for id in ExtensionSilenceWatch.browserBundleIDs {
            XCTAssertEqual(check(id), ClosedApps(browsers: false, zoom: true), id)
            XCTAssertEqual(check(id.lowercased() + ".nightly"), ClosedApps(browsers: false, zoom: true), id)
        }
        XCTAssertFalse(check("com.google.Chrome.app.abcdef").browsers, "an installed web app")
        XCTAssertEqual(check("com.google.ChromeRemoteDesktop"), ClosedApps(browsers: true, zoom: true), "needs a dot")
        XCTAssertEqual(check("com.apple.Safari"), ClosedApps(browsers: true, zoom: true))
    }

    func testZoomIsCheckedSeparately() {
        XCTAssertEqual(check("us.zoom.xos"), ClosedApps(browsers: true, zoom: false))
        XCTAssertEqual(check("us.zoom.CptHost"), ClosedApps(browsers: true, zoom: false))
    }

    func testAnUnclearListIsNeverClosed() {
        let unknown = ClosedApps(browsers: false, zoom: false)
        XCTAssertEqual(ClosedApps.check([], ownPID: 42), unknown)
        let safari = ClosedApps.App(pid: 50, bundleID: "com.apple.Safari", name: "Safari", path: nil)
        XCTAssertEqual(ClosedApps.check([safari], ownPID: 42), unknown, "Chrupio itself is missing")
        XCTAssertEqual(check(nil), unknown, "nothing says which app this is")
    }

    func testAnAppWithNoBundleIDIsCheckedByItsNameAndPath() {
        XCTAssertFalse(check(nil, name: "Google Chrome").browsers)
        XCTAssertFalse(check(nil, path: "/Applications/Arc.app/Contents/MacOS/Arc").browsers)
        XCTAssertFalse(check(nil, path: "/Applications/zoom.us.app/Contents/MacOS/zoom.us").zoom)
        XCTAssertEqual(check(nil, name: "java", path: "/usr/bin/java"), ClosedApps(browsers: true, zoom: true))
    }
}
