@testable import ChrupioAudio
import ChrupioCore
import Foundation
import XCTest

/// Stands in for the model files and the download. The model never loads, so no CoreML is used.
private final class FakeEchoModel: @unchecked Sendable {
    private let lock = NSLock()
    private var state = (present: false, released: false, fetches: 0, loads: 0, now: Date(timeIntervalSince1970: 1_000_000))
    var present: Bool {
        get { lock.withLock { state.present } }
        set { lock.withLock { state.present = newValue } }
    }
    var fetches: Int { lock.withLock { state.fetches } }
    var loads: Int { lock.withLock { state.loads } }
    private var released: Bool { lock.withLock { state.released } }

    func release() { lock.withLock { state.released = true } }
    func advance(_ seconds: TimeInterval) { lock.withLock { state.now += seconds } }

    func canceller() -> EchoCanceller {
        EchoCanceller(isPresent: { self.present },
                      load: {
                          self.lock.withLock { self.state.loads += 1 }
                          throw CocoaError(.fileReadCorruptFile)
                      },
                      fetch: {
                          self.lock.withLock { self.state.fetches += 1 }
                          while !self.released { try? await Task.sleep(nanoseconds: 5_000_000) }
                          throw CocoaError(.fileWriteUnknown)
                      },
                      now: { self.lock.withLock { self.state.now } })
    }
}

private final class Outcome: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: String?
    var value: String? {
        get { lock.withLock { stored } }
        set { lock.withLock { stored = newValue } }
    }
}

final class EchoCancellerTests: XCTestCase {
    private var folder: URL!
    private var mic: AudioChunk!
    private var system: AudioChunk!

    override func setUpWithError() throws {
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("echo-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        mic = try chunk(.mic)
        system = try chunk(.system)
    }

    override func tearDownWithError() throws { try FileManager.default.removeItem(at: folder) }

    private func chunk(_ track: AudioChunk.Track) throws -> AudioChunk {
        let url = folder.appendingPathComponent("\(track.rawValue).wav")
        try WAVFile.write([Float](repeating: 0.1, count: ChunkWriter.sampleRate), sampleRate: ChunkWriter.sampleRate, to: url)
        return AudioChunk(track: track, index: 0, url: url, startOffset: 0, duration: 1, rms: 0.1)
    }

    /// "original" when the mic audio is used as it is; nil if `clean` hasn't returned within 2 s.
    private func clean(_ canceller: EchoCanceller) async throws -> String? {
        let outcome = Outcome()
        let mic = mic!, system = system!
        Task {
            do { outcome.value = try await canceller.clean(mic, system: [system]) == nil ? "original" : "cleaned" }
            catch { outcome.value = "error" }
        }
        let end = Date().addingTimeInterval(2)
        while outcome.value == nil, Date() < end { try await Task.sleep(nanoseconds: 5_000_000) }
        return outcome.value
    }

    func testAStuckDownloadNeverHoldsUpAChunkAndIsShared() async throws {
        let model = FakeEchoModel()
        defer { model.release() }
        let canceller = model.canceller()
        let first = try await clean(canceller)
        let second = try await clean(canceller)
        XCTAssertEqual(first, "original")
        XCTAssertEqual(second, "original")
        // The download starts on its own task.
        let end = Date().addingTimeInterval(2)
        while model.fetches == 0, Date() < end { try await Task.sleep(nanoseconds: 5_000_000) }
        XCTAssertEqual(model.fetches, 1)
        XCTAssertEqual(model.loads, 1, "nothing loads files that are being downloaded")
    }

    /// The files are there but don't load (a partial model): they are repaired, but not for every chunk.
    func testAModelThatWontLoadIsRepairedAtMostEveryTenMinutes() async throws {
        let model = FakeEchoModel()
        model.present = true
        model.release()
        let canceller = model.canceller()
        let first = try await clean(canceller)
        await canceller.waitForFetch()
        XCTAssertEqual(first, "original")
        XCTAssertEqual(model.fetches, 1)

        model.advance(EchoCanceller.retryAfter - 1)
        let early = try await clean(canceller)
        await canceller.waitForFetch()
        XCTAssertEqual(early, "original")
        XCTAssertEqual(model.fetches, 1)
        XCTAssertEqual(model.loads, 2, "a working model is picked up straight away")

        model.advance(1)
        _ = try await clean(canceller)
        await canceller.waitForFetch()
        XCTAssertEqual(model.fetches, 2)
    }

    /// Guard: passes before the fix.
    func testSilentCallAudioNeedsNoModel() async throws {
        let model = FakeEchoModel()
        defer { model.release() }
        let result = try await model.canceller().clean(mic, system: [])
        XCTAssertNil(result)
        XCTAssertEqual(model.fetches, 0)
        XCTAssertEqual(model.loads, 0)
    }

    /// Guard: passes before the fix.
    func testLaunchNeitherLoadsNorDownloadsAPresentModel() async throws {
        let model = FakeEchoModel()
        model.present = true
        model.release()
        let canceller = model.canceller()
        await canceller.download()
        await canceller.waitForFetch()
        XCTAssertEqual(model.fetches, 0)
        XCTAssertEqual(model.loads, 0)
    }
}
