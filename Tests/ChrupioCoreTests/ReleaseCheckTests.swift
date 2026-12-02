import Foundation
@testable import ChrupioCore
import XCTest

final class ReleaseCheckTests: XCTestCase {
    private func body(_ tag: String) throws -> Data {
        try JSONSerialization.data(withJSONObject: ["tag_name": tag, "html_url": "https://evil.example", "body": "text"])
    }

    private func newer(_ tag: String, than build: String?) throws -> ReleaseCheck.Release? {
        try ReleaseCheck.newerRelease(status: 200, body: body(tag), currentBuild: build)
    }

    func testOnlyAHigherBuildIsReportedWhateverTheVersion() throws {
        XCTAssertEqual(try newer("v1.0.0-b10001", than: "10000"), ReleaseCheck.Release(version: "1.0.0", build: 10001))
        XCTAssertNil(try newer("v1.0.0-b10000", than: "10000"))
        XCTAssertNil(try newer("v1.0.0-b10000", than: "10001"), "never offers a downgrade")
        XCTAssertEqual(try newer("v0.9.0-b10001", than: "10000"), ReleaseCheck.Release(version: "0.9.0", build: 10001))
        XCTAssertNil(try newer("v2.0.0-b10000", than: "10000"), "a higher version with the same build is not newer")
        XCTAssertEqual(try newer("v1.0.0-b100000", than: "99999")?.build, 100_000, "builds are compared as numbers")
        XCTAssertEqual(try newer("v1.0.0-b99999999", than: "10000")?.build, 99_999_999)
    }

    func testAnythingButAPlainReleaseTagIsAnError() throws {
        for tag in ["v1.0.0", "v1.1.0", "v1.0.0-b306", "v1.0.0-b9999", "v1.0.0-b010000", "v1.0.0-b100000000", "v1.0.0-b", "v1.0.0-b-10001",
                    "v1.0.0-b10001-beta", "v1.0.0-b10001.1", "v1.0.0-B10001", "V1.0.0-b10001", "1.0.0-b10001", "v1.0-b10001",
                    "v12345.0.0-b10001", "v1.100.0-b10001", "v1.0.100-b10001", " v1.0.0-b10001", "v1.0.0-b10001 ", "v1.0.0 -b10001",
                    "v1.0.0-b10001\n", "v1.0.0-b10001\nRun this", "v1.0.0-b10001/../..", "v١.٠.٠-b10001", "v1.0.0-b١٠٠٠١", "v1.0.0-b１０００１",
                    "v1.0.0-b10001\u{301}", "v1.0.0-b1\u{301}0001", "v1\u{301}.0.0-b10001", "v1.0.0-b10001\u{20E3}", "v1.0.0-b10001\u{FE0F}", "latest", ""] {
            XCTAssertThrowsError(try newer(tag, than: "10000"), tag.debugDescription)
        }
        XCTAssertThrowsError(try ReleaseCheck.newerRelease(status: 200, body: Data("<html>".utf8), currentBuild: "10000"))
        XCTAssertThrowsError(try ReleaseCheck.newerRelease(status: 403, body: body("v1.0.0-b10001"), currentBuild: "10000"), "rate limit")
        XCTAssertThrowsError(try ReleaseCheck.newerRelease(status: 404, body: Data("{}".utf8), currentBuild: "10000"), "no release")
    }

    func testAnUnknownCurrentBuildFailsTheCheck() {
        for build in [nil, "", "dev", "306", "010000", "10000 ", "-10000", "1.0.0", "10000\u{301}", "١٠٠٠٠", "100000000"] {
            XCTAssertThrowsError(try newer("v1.0.0-b10001", than: build), build?.debugDescription ?? "missing") {
                XCTAssertEqual($0 as? ReleaseCheck.Failure, .unknownCurrentBuild)
            }
        }
    }

    func testThePageIsBuiltFromTheParsedTagNotFromTheAnswer() throws {
        let release = try XCTUnwrap(try newer("v1.0.0-b10001", than: "10000"))
        XCTAssertEqual(ReleaseCheck.releasePage(release)?.absoluteString,
                       "https://github.com/ToSn0w/chrupio/releases/tag/v1.0.0-b10001")
        XCTAssertNil(ReleaseCheck.releasePage(ReleaseCheck.Release(version: "../x", build: 10001)))
        XCTAssertNil(ReleaseCheck.releasePage(ReleaseCheck.Release(version: "1.0.0", build: 306)))
    }

    func testTheRequestSendsNothingAboutTheUser() {
        let request = ReleaseCheck.request()
        XCTAssertEqual(request.url?.absoluteString, "https://api.github.com/repos/ToSn0w/chrupio/releases/latest")
        XCTAssertEqual(request.allHTTPHeaderFields, ["Accept": "application/vnd.github+json", "Accept-Language": "en", "User-Agent": "Chrupio"],
                       "URLSession would otherwise send the user's own language list")
        XCTAssertNil(request.httpBody)
    }

    func testTheWholeCheckEndsWithin30Seconds() {
        XCTAssertEqual(ReleaseCheck.sessionConfiguration().timeoutIntervalForResource, 30)
    }

    func testAFailedOrSkippedBackgroundCheckIsTriedAgainSooner() {
        XCTAssertEqual(ReleaseCheck.nextCheckDelay(after: .succeeded), .seconds(24 * 60 * 60))
        XCTAssertEqual(ReleaseCheck.nextCheckDelay(after: .failed), .seconds(60 * 60))
        XCTAssertEqual(ReleaseCheck.nextCheckDelay(after: .skipped), .seconds(60 * 60))
    }

    func testAnAnswerUpToTheLimitIsReadWhole() async throws {
        let body = Data((0..<ReleaseCheck.maxResponseBytes).map { UInt8(truncatingIfNeeded: $0) })
        XCTAssertEqual(ReleaseCheck.maxResponseBytes, 1_048_576)
        let read = try await ReleaseCheck.read(CountedBytes(body: body, counter: ByteCounter()))
        XCTAssertEqual(read, body)
        let empty = try await ReleaseCheck.read(CountedBytes(body: Data(), counter: ByteCounter()))
        XCTAssertEqual(empty, Data())
    }

    func testReadingStopsAtTheFirstByteOverTheLimit() async {
        let counter = ByteCounter()
        do {
            _ = try await ReleaseCheck.read(CountedBytes(body: Data(repeating: 0x20, count: 1000), counter: counter), limit: 10)
            XCTFail("an answer over the limit must be refused")
        } catch {
            XCTAssertEqual(error as? ReleaseCheck.Failure, .tooLarge)
        }
        XCTAssertEqual(counter.value, 11, "the rest of the answer is never read")
    }
}

private final class ByteCounter: @unchecked Sendable {
    var value = 0
}

/// Hands out `body` one byte at a time, like URLSession.AsyncBytes, and counts the bytes taken.
private struct CountedBytes: AsyncSequence, Sendable {
    let body: Data
    let counter: ByteCounter

    struct AsyncIterator: AsyncIteratorProtocol {
        let body: Data
        let counter: ByteCounter
        var index = 0

        mutating func next() async throws -> UInt8? {
            guard index < body.count else { return nil }
            defer { index += 1 }
            counter.value += 1
            return body[index]
        }
    }

    func makeAsyncIterator() -> AsyncIterator { AsyncIterator(body: body, counter: counter) }
}
