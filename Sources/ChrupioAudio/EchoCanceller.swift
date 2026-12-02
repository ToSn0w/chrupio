import FluidAudio
import Foundation
import ChrupioCore
import os

private let log = Logger(subsystem: "Chrupio", category: "echo")

/// Removes the call audio that leaked from the speakers into the mic, with FluidAudio's LocalVQE model.
/// The model is downloaded once (to ~/Library/Application Support/FluidAudio); it then runs on this Mac.
public actor EchoCanceller {
    public static let shared = EchoCanceller()
    /// The wait between downloads, even after one that worked: its model may still not load.
    static let retryAfter: TimeInterval = 600

    static let directory = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("FluidAudio/Models", isDirectory: true)
        .appendingPathComponent(Repo.localVqe.folderName, isDirectory: true)

    private let isPresent: @Sendable () -> Bool
    private let load: @Sendable () throws -> LocalVqeManager
    private let fetch: @Sendable () async throws -> Void
    private let now: @Sendable () -> Date
    private var manager: LocalVqeManager?
    private var fetching: Task<Void, Never>?
    private var nextFetch = Date.distantPast

    /// - Parameter load: reads the local files and never downloads.
    /// - Parameter fetch: downloads the model, or replaces one that won't load.
    init(isPresent: @escaping @Sendable () -> Bool = {
             let config = LocalVqeConfig.default
             let file = ModelNames.LocalVQE.modelFile(variant: config.variant, chunk: config.chunk)
             return FileManager.default.fileExists(atPath: EchoCanceller.directory.appendingPathComponent(file).path)
         },
         load: @escaping @Sendable () throws -> LocalVqeManager = { try LocalVqeManager(modelDirectory: EchoCanceller.directory) },
         fetch: @escaping @Sendable () async throws -> Void = { _ = try await LocalVqeManager() },
         now: @escaping @Sendable () -> Date = { Date() }) {
        self.isPresent = isPresent
        self.load = load
        self.fetch = fetch
        self.now = now
    }

    /// The loaded model, or nil while it isn't ready. Never waits for a download.
    private func model() -> LocalVqeManager? {
        if let manager { return manager }
        // A download or repair may be replacing the files.
        guard fetching == nil else { return nil }
        do {
            manager = try load()
        } catch {
            log.error("echo model isn't ready, using the original audio: \(error.localizedDescription, privacy: .public)")
            startFetch()
        }
        return manager
    }

    private func startFetch() {
        guard fetching == nil, now() >= nextFetch else { return }
        let fetch = fetch
        fetching = Task.detached(priority: .utility) { [weak self] in
            do { try await fetch() } catch { log.error("echo model download failed: \(error.localizedDescription, privacy: .public)") }
            await self?.fetchEnded()
        }
    }

    private func fetchEnded() {
        fetching = nil
        nextFetch = now().addingTimeInterval(Self.retryAfter)
    }

    /// Starts the download at launch if the model is missing, and returns straight away. A model that is there isn't
    /// loaded; if it's broken, the first chunk that needs it starts the repair.
    public func download() {
        if !isPresent() { startFetch() }
    }

    /// Waits for the running download, if any (for tests).
    func waitForFetch() async { await fetching?.value }

    /// Frees the model between meetings; the next `clean` loads it again.
    public func release() { manager = nil }

    /// A cleaned copy of the mic chunk in a temporary WAV, or nil when the call audio was silent or the model isn't ready.
    /// The caller deletes the file; the saved recording is never changed.
    public func clean(_ mic: AudioChunk, system: [AudioChunk]) async throws -> URL? {
        guard let reference = EchoReference.samples(for: mic, system: system) else { return nil }
        var samples = try WAVFile.read(mic.url)
        guard !samples.isEmpty else { return nil }
        let length = min(samples.count, reference.count)
        samples.removeLast(samples.count - length)
        guard let manager = model() else { return nil }
        let cleaned = try await manager.process(mic: samples, reference: Array(reference.prefix(length)))
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("chrupio-clean-\(UUID().uuidString).wav")
        try WAVFile.write(cleaned, sampleRate: ChunkWriter.sampleRate, to: url)
        return url
    }
}
