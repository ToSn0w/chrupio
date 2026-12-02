import Foundation
@testable import ChrupioCore
import XCTest

final class StopBlocksTests: XCTestCase {
    private let t0 = Date(timeIntervalSince1970: 1_000_000)

    private func tab(_ id: Int, _ platform: Platform, code: String? = nil, callId: Int = 100) -> MeetingCandidate {
        MeetingCandidate(key: "chrome-tab:\(id)#\(callId)", platform: platform,
                         url: code.map { "https://meet.google.com/\($0)?authuser=0" }, replaces: "app:chrome")
    }
    private let zoomApp = MeetingCandidate(key: "zoom", platform: .zoom)
    private let chromeMic = MeetingCandidate(key: "app:chrome", platform: .other)
    private let teamsApp = MeetingCandidate(key: "app:teams", platform: .teams)

    private func stopped(_ calls: MeetingCandidate...) -> StopBlocks {
        var blocks = StopBlocks()
        blocks.stop(calls, now: t0)
        return blocks
    }

    func testMeetCodeComesOnlyFromAMeetLink() {
        func code(_ url: String?, _ platform: Platform = .meet) -> String? {
            MeetingCandidate(key: "chrome-tab:1", platform: platform, url: url).meetCode
        }
        XCTAssertEqual(code("https://meet.google.com/ABC-defg-hij?pli=1"), "abc-defg-hij")
        XCTAssertEqual(code("https://meet.google.com/abc-defg-hij/x"), "abc-defg-hij")
        for url in [nil, "http://meet.google.com/abc-defg-hij", "https://evil.example/abc-defg-hij",
                    "https://meet.google.com.evil.example/abc-defg-hij", "https://meet.google.com/lookup/abc-defg-hij",
                    "https://meet.google.com/abc-defg-hijk", "https://meet.google.com/abc-defg-hij%0A", "https://meet.google.com/"] {
            XCTAssertNil(code(url), url ?? "nil")
        }
        XCTAssertNil(code("https://meet.google.com/abc-defg-hij", .teams))
    }

    func testOnlyThatMeetCodeIsBlocked() {
        let blocks = stopped(tab(7, .meet, code: "abc-defg-hij"))
        XCTAssertEqual(blocks.match(tab(9, .meet, code: "abc-defg-hij", callId: 200)), .same)
        XCTAssertNil(blocks.match(tab(7, .meet, code: "xyz-defg-hij", callId: 200)))
        XCTAssertNil(blocks.match(tab(8, .teams)))
        XCTAssertNil(blocks.match(zoomApp))
        XCTAssertNil(StopBlocks().match(chromeMic), "nothing is blocked before a Stop")
    }

    func testAMeetCallWithNoCodeIsUnclear() {
        XCTAssertEqual(stopped(tab(7, .meet, code: "abc-defg-hij")).match(tab(8, .meet)), .unclear)
        let noCode = stopped(tab(7, .meet))
        XCTAssertEqual(noCode.match(tab(8, .meet, code: "abc-defg-hij")), .unclear, "every Meet call")
        XCTAssertEqual(noCode.match(tab(7, .meet)), .same, "the same callId is the same call")
    }

    func testOtherPlatformsAreBlockedAsAWhole() {
        for platform in [Platform.teams, .slack, .zoom] {
            let blocks = stopped(tab(7, platform))
            XCTAssertEqual(blocks.match(tab(7, platform)), .same)
            XCTAssertEqual(blocks.match(tab(7, platform, callId: 200)), .unclear)
            for other in [Platform.meet, .teams, .slack, .zoom] where other != platform {
                XCTAssertNil(blocks.match(tab(8, other)), "\(platform) doesn't block \(other)")
            }
        }
        XCTAssertEqual(stopped(tab(7, .zoom)).match(zoomApp), .unclear)
        XCTAssertEqual(stopped(zoomApp).match(tab(7, .zoom)), .unclear)
        XCTAssertEqual(stopped(zoomApp).match(zoomApp), .unclear, "Zoom's key never changes, so it proves nothing")
        XCTAssertEqual(stopped(teamsApp).match(tab(7, .teams)), .unclear)
    }

    func testChromeMicOnlyIsCoveredBothWays() {
        let mic = stopped(chromeMic)
        for call in [tab(1, .meet, code: "abc-defg-hij"), tab(2, .teams), tab(3, .slack), tab(4, .zoom), zoomApp, chromeMic] {
            XCTAssertEqual(mic.match(call), .unclear, call.key)
        }
        XCTAssertNil(mic.match(teamsApp), "a desktop app isn't a browser call")
        for call in [tab(1, .meet, code: "abc-defg-hij"), tab(2, .teams), tab(3, .slack), tab(4, .zoom), zoomApp, teamsApp] {
            XCTAssertEqual(stopped(call).match(chromeMic), .unclear, call.key)
        }
    }

    func testAStopWithNoCallDetailsAddsNothing() {
        let manual = MeetingCandidate(key: "manual", platform: .other)
        XCTAssertNil(stopped(manual).saved)
        XCTAssertNil(stopped().saved)
    }

    func testEveryBlockEndsTwelveHoursAfterTheLatestStop() {
        var blocks = stopped(tab(7, .teams))
        blocks.stop([], now: t0 + 3_600) // No call was open, but it's still the latest Stop.
        XCTAssertEqual(blocks.saved?.lastStop, t0 + 3_600)
        XCTAssertFalse(blocks.expire(now: t0 + 13 * 3_600 - 1))
        XCTAssertNotNil(blocks.match(tab(7, .teams)))
        XCTAssertTrue(blocks.expire(now: t0 + 13 * 3_600))
        XCTAssertNil(blocks.match(tab(7, .teams)))
    }

    /// Checks every 2 s from `from` up to and including `to`. Returns when a block first ended.
    private func check(_ blocks: inout StopBlocks, browsers: Bool = true, zoom: Bool = true,
                       from: TimeInterval, to: TimeInterval) -> TimeInterval? {
        var ended: TimeInterval?
        for uptime in stride(from: from, through: to, by: 2)
        where blocks.check(browsersClosed: browsers, zoomClosed: zoom, now: t0 + 60, uptime: uptime) {
            ended = ended ?? uptime
        }
        return ended
    }

    func testTenMinutesWithAppsClosed() {
        var meet = stopped(tab(7, .meet, code: "abc-defg-hij"))
        XCTAssertEqual(check(&meet, zoom: false, from: 0, to: 700), 600, "Meet doesn't wait for Zoom")
        XCTAssertNil(meet.saved)
        for call in [zoomApp, tab(7, .zoom), chromeMic] {
            var blocks = stopped(call)
            XCTAssertNil(check(&blocks, zoom: false, from: 0, to: 700), call.key)
            XCTAssertEqual(check(&blocks, from: 702, to: 1_400), 1_302, call.key)
        }
        var desktop = stopped(teamsApp)
        XCTAssertNil(check(&desktop, from: 0, to: 2_000), "closing browsers doesn't close the Teams app")
        var both = stopped(teamsApp, tab(7, .slack))
        XCTAssertEqual(check(&both, from: 0, to: 700), 600)
        XCTAssertNotNil(both.match(teamsApp))
        XCTAssertNil(both.match(tab(7, .slack)), "each block ends by itself")
    }

    func testAnOpenOrUnclearAppOrALongGapRestartsTheTenMinutes() {
        var blocks = stopped(tab(7, .teams))
        XCTAssertNil(check(&blocks, from: 0, to: 598))
        XCTAssertNil(check(&blocks, browsers: false, from: 600, to: 600))
        XCTAssertEqual(check(&blocks, from: 602, to: 1_300), 1_202)

        blocks = stopped(tab(7, .teams))
        XCTAssertNil(check(&blocks, from: 0, to: 500))
        XCTAssertNil(check(&blocks, from: 600, to: 1_198), "100 s without a check")
        XCTAssertEqual(check(&blocks, from: 1_200, to: 1_200), 1_200)

        blocks = stopped(tab(7, .teams))
        XCTAssertNil(check(&blocks, from: 0, to: 500))
        blocks.stop([tab(7, .teams)], now: t0 + 30)
        XCTAssertEqual(check(&blocks, from: 502, to: 1_200), 1_102, "a new Stop restarts it")
    }
}

final class StopFileTests: XCTestCase {
    private var folder: URL!
    private var file: URL { folder.appendingPathComponent("stop-blocks.json") }

    override func setUpWithError() throws {
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("stop-\(UUID().uuidString)", isDirectory: true)
        try FilePermissions.ensurePrivateDirectory(folder)
    }

    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: folder) }

    private func blocks() -> StopBlocks {
        var blocks = StopBlocks()
        blocks.stop([MeetingCandidate(key: "chrome-tab:7#100", platform: .meet, title: "Secret title",
                                      url: "https://meet.google.com/abc-defg-hij?authuser=ann@example.com")],
                    now: Date(timeIntervalSince1970: 1_000_000))
        return blocks
    }

    func testSavedStateComesBackPrivately() throws {
        XCTAssertEqual(StopFile.read(file), .blocks(nil), "no file yet")
        let saved = try XCTUnwrap(blocks().saved)
        try StopFile.write(saved, to: file)
        XCTAssertEqual(StopFile.read(file), .blocks(saved))
        let mode = try FileManager.default.attributesOfItem(atPath: file.path)[.posixPermissions] as? Int
        XCTAssertEqual(mode, 0o600)
        let text = try String(contentsOf: file, encoding: .utf8)
        XCTAssertTrue(text.contains("abc-defg-hij"))
        for secret in ["Secret", "authuser", "ann@", "google.com", "chrome-tab"] { XCTAssertFalse(text.contains(secret), secret) }
    }

    func testTheFileGoesAwayWithTheLastBlock() throws {
        try StopFile.write(blocks().saved, to: file)
        try StopFile.write(nil, to: file)
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
        XCTAssertNoThrow(try StopFile.write(nil, to: file), "already gone is fine")
    }

    func testAFailedWriteIsReported() {
        let missing = folder.appendingPathComponent("missing/stop-blocks.json")
        XCTAssertThrowsError(try StopFile.write(blocks().saved, to: missing))
    }

    func testADamagedOrUnsafeFileIsReported() throws {
        try FilePermissions.writePrivately(Data("{\"lastStop\":".utf8), to: file)
        XCTAssertEqual(StopFile.read(file), .damaged)
        try StopFile.write(blocks().saved, to: file)
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: file.path)
        XCTAssertEqual(StopFile.read(file), .damaged)
    }
}
