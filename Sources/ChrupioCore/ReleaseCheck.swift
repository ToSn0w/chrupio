import Foundation

/// Asks GitHub for the newest release. Chrupio only shows that a newer build exists: it never downloads or installs
/// one. Releases can share a version, so only the build number says which is newer. Only a strict vX.Y.Z-bN tag is
/// read from the answer, so nothing else GitHub returns reaches the screen.
public enum ReleaseCheck {
    public enum Failure: Error, Equatable { case badResponse, tooLarge, unknownCurrentBuild }

    public struct Release: Equatable, Sendable {
        public let version: String
        public let build: Int
        var tag: String { "v\(version)-b\(build)" }
    }

    /// How a background check ended; `skipped` means the user's own check was running.
    public enum BackgroundOutcome: Sendable { case succeeded, failed, skipped }

    /// The most that is read from GitHub's answer.
    public static let maxResponseBytes = 1_048_576

    public static let installCommand =
        #"/bin/bash -c "$(curl -fsSL https://raw.githubusercontent.com/ToSn0w/chrupio/main/scripts/get.sh)""#

    public static func request() -> URLRequest {
        var request = URLRequest(url: URL(string: "https://api.github.com/repos/ToSn0w/chrupio/releases/latest")!,
                                 cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 15)
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        // Set here, or URLSession sends the user's own language list.
        request.setValue("en", forHTTPHeaderField: "Accept-Language")
        request.setValue("Chrupio", forHTTPHeaderField: "User-Agent")
        return request
    }

    /// Ephemeral: no cookies, cache or stored credentials. The whole answer must arrive within 30 seconds.
    public static func sessionConfiguration() -> URLSessionConfiguration {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForResource = 30
        return configuration
    }

    /// Reads an answer as it arrives and stops at the first byte over `limit`.
    public static func read<Bytes: AsyncSequence & Sendable>(_ bytes: Bytes, limit: Int = maxResponseBytes) async throws -> Data
    where Bytes.Element == UInt8 {
        var body = Data()
        for try await byte in bytes {
            guard body.count < limit else { throw Failure.tooLarge }
            body.append(byte)
        }
        return body
    }

    public static func nextCheckDelay(after outcome: BackgroundOutcome) -> Duration {
        switch outcome {
        case .succeeded: .seconds(24 * 60 * 60)
        case .failed, .skipped: .seconds(60 * 60)
        }
    }

    /// The newest release when its build is higher than `currentBuild` (the app's CFBundleVersion), else nil. Throws
    /// when the answer can't be trusted or the app's own build isn't known.
    public static func newerRelease(status: Int, body: Data, currentBuild: String?) throws -> Release? {
        struct Answer: Decodable { let tag_name: String }
        guard let current = currentBuild.flatMap(buildNumber) else { throw Failure.unknownCurrentBuild }
        guard status == 200, let answer = try? JSONDecoder().decode(Answer.self, from: body),
              let release = release(fromTag: answer.tag_name) else { throw Failure.badResponse }
        return release.build > current ? release : nil
    }

    static func release(fromTag tag: String) -> Release? {
        guard let match = tag.wholeMatch(of: /v([0-9]{1,4}\.[0-9]{1,2}\.[0-9]{1,2})-b([0-9]+)/),
              let build = buildNumber(String(match.2)) else { return nil }
        return Release(version: String(match.1), build: build)
    }

    /// Five to eight digits with no leading zero, as in BUILD.txt.
    private static func buildNumber(_ text: String) -> Int? {
        guard text.wholeMatch(of: /[1-9][0-9]{4,7}/) != nil else { return nil }
        return Int(text)
    }

    public static func releasePage(_ release: Release) -> URL? {
        guard self.release(fromTag: release.tag) == release else { return nil }
        return URL(string: "https://github.com/ToSn0w/chrupio/releases/tag/\(release.tag)")
    }
}
