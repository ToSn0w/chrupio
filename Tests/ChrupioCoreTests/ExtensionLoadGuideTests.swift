import Foundation
@testable import ChrupioCore
import XCTest

final class ExtensionLoadGuideTests: XCTestCase {
    private var root: URL!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("load-guide-\(UUID())", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: root) }

    private func write(_ object: [String: Any], _ path: String) throws {
        let url = root.appendingPathComponent(path)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try JSONSerialization.data(withJSONObject: object).write(to: url)
    }

    private func profiles(_ names: [String]) throws {
        try write(["profile": ["info_cache": Dictionary(uniqueKeysWithValues: names.map { ($0, ["name": $0]) })]], "Local State")
    }

    func testReportsProfileLoadingDesktopCopy() throws {
        try profiles(["Default", "Profile 1"])
        try write(["extensions": ["settings": ["a": ["path": "/Users/x/Library/Application Support/Chrupio/ChromeExtension"]]]], "Default/Secure Preferences")
        try write(["extensions": ["settings": ["b": ["path": "/Users/x/Desktop/Chrupio Chrome Extension"]]]], "Profile 1/Preferences")
        XCTAssertTrue(ExtensionPackage.anyProfileLoadsLegacyCopy(chromeFolder: root))
    }

    func testNoProfileLoadingDesktopCopy() throws {
        try profiles(["Default"])
        try write(["extensions": ["settings": ["a": ["path": "/Users/x/Library/Application Support/Chrupio/ChromeExtension"]]]], "Default/Secure Preferences")
        XCTAssertFalse(ExtensionPackage.anyProfileLoadsLegacyCopy(chromeFolder: root))
    }

    func testMissingChromeFolderLoadsNothing() {
        XCTAssertFalse(ExtensionPackage.anyProfileLoadsLegacyCopy(chromeFolder: root.appendingPathComponent("none")))
    }

    func testMovedNoticeShownWhenLoadedOrPresentAndNamesTheNewFolder() throws {
        let folder = "~/Documents/Chrupio/Chrome Extension"
        XCTAssertNil(ExtensionLoadGuide.movedFolderNotice(profileLoadsLegacy: false, legacyExists: false, folder: folder))
        let present = try XCTUnwrap(ExtensionLoadGuide.movedFolderNotice(profileLoadsLegacy: false, legacyExists: true, folder: folder))
        let loaded = try XCTUnwrap(ExtensionLoadGuide.movedFolderNotice(profileLoadsLegacy: true, legacyExists: false, folder: folder))
        XCTAssertNotEqual(loaded, present)
        for notice in [present, loaded] {
            XCTAssertTrue(notice.contains(folder))
            XCTAssertFalse(notice.contains("Library"))
        }
    }

    func testStepsAreInOrderAndNameThePickerAndTheFolderInUse() {
        let steps = ExtensionLoadGuide.steps()
        XCTAssertEqual(steps.count, 5)
        XCTAssertTrue(steps[0].contains("chrome://extensions"))
        XCTAssertTrue(steps[3].contains("Documents") && steps[3].contains("Cmd+Shift+G"))
        XCTAssertTrue(steps[4].contains("Chrome Extension folder"))
        XCTAssertFalse((steps + [ExtensionLoadGuide.developerModeNote]).joined().localizedCaseInsensitiveContains("web store"))

        let fallback = ExtensionLoadGuide.steps(folderName: ExtensionPackage.folderName, inDocuments: false)
        XCTAssertFalse(fallback.joined().contains("Documents"), "the fallback folder is not in Documents")
        XCTAssertTrue(fallback[3].contains("Cmd+Shift+G"))
        XCTAssertTrue(fallback[4].contains("ChromeExtension folder"))
        XCTAssertTrue(ExtensionLoadGuide.documentsFallbackNote.contains("Files and Folders"))
    }

    func testRefusedCopyNoteOffersReloadOnlyWhenItCanHelp() {
        let folder = "~/Documents/Chrupio/Chrome Extension"
        let plain = ExtensionLoadGuide.refusedCopyNote(folder: folder, legacyExists: false)
        XCTAssertTrue(plain.contains("1. In chrome://extensions click the reload arrow on Chrupio Companion."))
        XCTAssertTrue(plain.contains("2. If this note is still here after 30 seconds, remove Chrupio Companion and load it again from \(folder)."))
        let legacy = ExtensionLoadGuide.refusedCopyNote(folder: folder, legacyExists: true)
        XCTAssertFalse(legacy.contains("reload arrow"), "reloading the Desktop copy reads the same old files")
        XCTAssertTrue(legacy.contains("remove Chrupio Companion") && legacy.contains(folder))
        XCTAssertTrue(ExtensionLoadGuide.silentNote(folder: folder).contains(folder))
        XCTAssertFalse(ExtensionLoadGuide.missingKeyNote(file: "~/x/extension-token").contains("reload"))
    }

    // MARK: - Where the folder goes

    private func makeSource(version: String = "1.1.0") throws -> URL {
        let source = root.appendingPathComponent("source", isDirectory: true)
        try FileManager.default.createDirectory(at: source.appendingPathComponent("lib"), withIntermediateDirectories: true)
        try Data(#"{"version":"\#(version)"}"#.utf8).write(to: source.appendingPathComponent("manifest.json"))
        try Data("a".utf8).write(to: source.appendingPathComponent("lib/common.js"))
        return source
    }

    func testNewInstallGetsOnlyTheDocumentsFolder() throws {
        let source = try makeSource()
        let documents = root.appendingPathComponent("Moved Documents", isDirectory: true)
        let support = root.appendingPathComponent("Support/Chrupio", isDirectory: true)
        let expected = documents.appendingPathComponent("Chrupio/Chrome Extension", isDirectory: true)
        XCTAssertEqual(ExtensionPackage.expectedPlacement(documents: documents, support: support).folder.path, expected.path)

        let placement = try ExtensionPackage.place(from: source, documents: documents, support: support)
        XCTAssertEqual(placement.folder.path, expected.path)
        XCTAssertTrue(placement.inDocuments)
        XCTAssertNil(placement.documentsError)
        XCTAssertEqual(ExtensionPackage.version(in: expected), "1.1.0")
        XCTAssertFalse(FileManager.default.fileExists(atPath: ExtensionPackage.installedFolder(support: support).path))
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: expected.deletingLastPathComponent().path), ["Chrome Extension"],
                       "no staging folder left beside it")

        // Deleted by the user: the next look at the steps brings it back.
        try FileManager.default.removeItem(at: expected)
        XCTAssertEqual(try ExtensionPackage.place(from: source, documents: documents, support: support), placement)
        XCTAssertEqual(ExtensionPackage.version(in: expected), "1.1.0")
    }

    func testExistingApplicationSupportCopyKeepsGettingUpdates() throws {
        let source = try makeSource(version: "1.0.0")
        let documents = root.appendingPathComponent("Documents", isDirectory: true)
        let support = root.appendingPathComponent("Support/Chrupio", isDirectory: true)
        let old = try ExtensionPackage.install(from: source, support: support)
        try Data(#"{"version":"1.1.0"}"#.utf8).write(to: source.appendingPathComponent("manifest.json"))

        let placement = try ExtensionPackage.place(from: source, documents: documents, support: support)
        XCTAssertTrue(placement.inDocuments, "guidance points at Documents")
        XCTAssertEqual(ExtensionPackage.version(in: placement.folder), "1.1.0")
        XCTAssertEqual(ExtensionPackage.version(in: old), "1.1.0", "the copy an existing user's Chrome loads is refreshed, not removed")
    }

    func testFallsBackToApplicationSupportWhenDocumentsCannotBeWritten() throws {
        let source = try makeSource()
        let support = root.appendingPathComponent("Support/Chrupio", isDirectory: true)
        let documents = root.appendingPathComponent("Documents", isDirectory: true)
        try FileManager.default.createDirectory(at: documents, withIntermediateDirectories: true)
        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: documents.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: documents.path) }

        let denied = try ExtensionPackage.place(from: source, documents: documents, support: support)
        XCTAssertEqual(denied.folder.path, ExtensionPackage.installedFolder(support: support).path)
        XCTAssertFalse(denied.inDocuments)
        XCTAssertNotNil(denied.documentsError)
        XCTAssertEqual(ExtensionPackage.version(in: denied.folder), "1.1.0")

        let none = try ExtensionPackage.place(from: source, documents: nil, support: support)
        XCTAssertEqual(none.folder.path, denied.folder.path)
        XCTAssertFalse(ExtensionPackage.expectedPlacement(documents: nil, support: support).inDocuments)

        // Access allowed later: the next write moves the guidance to Documents and leaves the fallback copy.
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: documents.path)
        XCTAssertTrue(try ExtensionPackage.place(from: source, documents: documents, support: support).inDocuments)
        XCTAssertTrue(FileManager.default.fileExists(atPath: denied.folder.path))
    }

    func testProfileLoadingTheDocumentsFolderCountsAsLoaded() throws {
        try profiles(["Default"])
        try write(["extensions": ["settings": ["a": ["path": "/Users/x/Documents/Chrupio/Chrome Extension", "state": 1]]]], "Default/Secure Preferences")
        XCTAssertEqual(ExtensionPackage.chromeProfilesWithoutExtension(chromeFolder: root), [])
        XCTAssertFalse(ExtensionPackage.anyProfileLoadsLegacyCopy(chromeFolder: root))
    }

    // MARK: - A browser without the extension

    func testSilenceIsReportedAfterTwoMinutesOfARunningBrowser() {
        var watch = ExtensionSilenceWatch()
        let start = Date(timeIntervalSince1970: 1_000)
        func tick(_ seconds: TimeInterval, browser: Bool = true, connected: Bool = false, before: Bool = true) -> Bool {
            watch.tick(now: start.addingTimeInterval(seconds), browserRunning: browser, connected: connected, connectedBefore: before)
        }
        for second in stride(from: 0.0, to: 120, by: 2) { XCTAssertFalse(tick(second), "still within the grace at \(second) s") }
        XCTAssertTrue(tick(120))
        XCTAssertFalse(tick(122, connected: true), "a hello ends it")
        XCTAssertFalse(tick(124), "and the two minutes start again")
        XCTAssertFalse(tick(126, browser: false))
        for second in stride(from: 128.0, to: 248, by: 2) { XCTAssertFalse(tick(second)) }
        XCTAssertTrue(tick(248))
    }

    func testSilenceIsNotReportedForAUserWithoutTheExtensionOrAcrossSleep() {
        var watch = ExtensionSilenceWatch()
        let start = Date(timeIntervalSince1970: 1_000)
        for second in stride(from: 0.0, through: 600, by: 2) {
            XCTAssertFalse(watch.tick(now: start.addingTimeInterval(second), browserRunning: true, connected: false, connectedBefore: false))
        }
        watch = ExtensionSilenceWatch()
        for second in stride(from: 0.0, through: 100, by: 2) {
            XCTAssertFalse(watch.tick(now: start.addingTimeInterval(second), browserRunning: true, connected: false, connectedBefore: true))
        }
        // The Mac slept for an hour: the extension gets its two minutes again.
        for second in stride(from: 3_700.0, to: 3_820, by: 2) {
            XCTAssertFalse(watch.tick(now: start.addingTimeInterval(second), browserRunning: true, connected: false, connectedBefore: true))
        }
        XCTAssertTrue(watch.tick(now: start.addingTimeInterval(3_820), browserRunning: true, connected: false, connectedBefore: true))
    }

    func testBrowsersWithTheExtensionNarrowToTheOnesAlwaysRunning() {
        let chrome = "com.google.Chrome", brave = "com.brave.Browser"
        XCTAssertEqual(ExtensionSilenceWatch.browsersWithExtension(previous: [], runningAtHello: ["com.apple.finder"]), [])
        let first = ExtensionSilenceWatch.browsersWithExtension(previous: [], runningAtHello: [brave, "com.apple.finder", chrome])
        XCTAssertEqual(first, [chrome, brave])
        XCTAssertEqual(ExtensionSilenceWatch.browsersWithExtension(previous: first, runningAtHello: [chrome]), [chrome])
        XCTAssertEqual(ExtensionSilenceWatch.browsersWithExtension(previous: [chrome], runningAtHello: [brave]), [brave], "the extension moved")
        XCTAssertEqual(ExtensionSilenceWatch.browsersWithExtension(previous: [chrome], runningAtHello: []), [chrome])
        XCTAssertEqual(ExtensionSilenceWatch.browserBundleIDs.count, NativeMessagingHost.browserFolders.count)
    }
}
