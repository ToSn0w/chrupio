import Foundation

/// Chrome native messaging: how the extension gets its token (see LocalAPI.extensionTokenFile). Chrome starts
/// `chrupio-mcp` with the calling extension's origin as the first argument and only for the origins the host manifest
/// allows, then exchanges messages on stdin and stdout: a 4-byte length in the machine's byte order, then UTF-8 JSON.
public enum NativeMessagingHost {
    public static let name = "com.chrupio.host"
    public static let manifestFileName = name + ".json"

    /// The form Chrome uses in `allowed_origins` and passes to the host: the extension's origin with a closing slash.
    public static var allowedOrigin: String { ExtensionServer.extensionOrigin + "/" }

    /// True when `chrupio-mcp` was started by a browser as a native messaging host, whatever extension asked.
    public static func isHostInvocation(_ arguments: [String]) -> Bool {
        arguments.first?.hasPrefix("chrome-extension://") == true
    }

    /// Only the Chrupio extension gets the token, even if another extension is ever added to a manifest by hand.
    static func isChrupioExtension(_ origin: String) -> Bool {
        origin == allowedOrigin || origin == ExtensionServer.extensionOrigin
    }

    /// A request is one small object; anything longer is refused unread.
    static let maxRequestBytes = 4096

    static func frame(_ json: Data) -> Data {
        var length = UInt32(json.count)
        return Data(bytes: &length, count: 4) + json
    }

    /// The length a 4-byte header announces, nil when fewer than 4 bytes came.
    static func announcedLength(_ header: Data) -> Int? {
        guard header.count == 4 else { return nil }
        var length: UInt32 = 0
        withUnsafeMutableBytes(of: &length) { $0.copyBytes(from: header) }
        return Int(length)
    }

    /// One message from `read`, which returns up to the asked number of bytes and nil or empty data at the end.
    /// Nil when the input ends early or the message is longer than `maxRequestBytes`.
    static func readMessage(_ read: (Int) -> Data?) -> Data? {
        func exactly(_ count: Int) -> Data? {
            var data = Data()
            while data.count < count {
                guard let more = read(count - data.count), !more.isEmpty else { return nil }
                data.append(more)
            }
            return data
        }
        guard let header = exactly(4), let length = announcedLength(header),
              (1...maxRequestBytes).contains(length) else { return nil }
        return exactly(length)
    }

    private struct Request: Decodable { var kind: String }

    /// The framed answer and the exit code. The token is read only for `{"kind":"token"}` from the Chrupio extension;
    /// every other caller or message, and a missing or unsafe token file, gets `{"ok":false}` and a non-zero exit.
    static func respond(origin: String, message: Data?, token: () -> String?) -> (reply: Data, exitCode: Int32) {
        let refusal = (reply: frame(Data(#"{"ok":false}"#.utf8)), exitCode: Int32(1))
        guard isChrupioExtension(origin), let message,
              let request = try? JSONDecoder().decode(Request.self, from: message), request.kind == "token",
              let token = token(),
              let body = try? JSONEncoder().encode(["ok": AnyJSON.bool(true), "token": AnyJSON.string(token)]) else { return refusal }
        return (frame(body), 0)
    }

    /// What `chrupio-mcp` does as a host: answers one message and returns its exit code. It only reads the token:
    /// the app creates it at launch, so before the app's first run the answer is `{"ok":false}`.
    public static func run(origin: String, input: FileHandle = .standardInput, output: FileHandle = .standardOutput,
                           token: () -> String? = { (try? LocalAPI.readToken(at: LocalAPI.extensionTokenFile)) ?? nil }) -> Int32 {
        let message = readMessage { try? input.read(upToCount: $0) }
        let answer = respond(origin: origin, message: message, token: token)
        try? output.write(contentsOf: answer.reply)
        return answer.exitCode
    }

    // MARK: - Host manifest

    /// Where each Chromium-family browser keeps this account's settings, relative to ~/Library/Application Support.
    /// Each looks for host manifests in its own `NativeMessagingHosts` folder there.
    public static let browserFolders = [
        "Google/Chrome", "Google/Chrome Beta", "Google/Chrome Dev", "Google/Chrome Canary", "Chromium",
        "BraveSoftware/Brave-Browser", "Microsoft Edge", "Vivaldi", "Arc/User Data",
    ]

    /// The manifest that lets the Chrupio extension, and no other, start `hostPath`.
    public static func manifest(hostPath: String) -> Data {
        let manifest: [String: Any] = [
            "name": name,
            "description": "Gives the Chrupio Companion extension the token it sends to the Chrupio app.",
            "path": hostPath,
            "type": "stdio",
            "allowed_origins": [allowedOrigin],
        ]
        // Sorted keys keep the bytes the same from launch to launch, so an unchanged manifest is never rewritten.
        return (try? JSONSerialization.data(withJSONObject: manifest, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])) ?? Data()
    }

    /// Writes the manifest for every browser in `browserFolders` whose folder already exists under `applicationSupport`,
    /// when it is missing or differs. A browser that isn't installed gets no folder. Only the manifest is read or
    /// written, never a browser's own files. Returns the files written; a browser it can't write to is skipped.
    @discardableResult
    public static func installManifests(hostPath: String, applicationSupport: URL) -> [URL] {
        let content = manifest(hostPath: hostPath)
        guard !content.isEmpty else { return [] }
        let fm = FileManager.default
        var written: [URL] = []
        for browser in browserFolders {
            let browserFolder = applicationSupport.appendingPathComponent(browser, isDirectory: true)
            var isDirectory: ObjCBool = false
            guard fm.fileExists(atPath: browserFolder.path, isDirectory: &isDirectory), isDirectory.boolValue else { continue }
            let hosts = browserFolder.appendingPathComponent("NativeMessagingHosts", isDirectory: true)
            let file = hosts.appendingPathComponent(manifestFileName)
            if (try? Data(contentsOf: file)) == content { continue }
            do {
                // Only this one folder is made; the browser's own folder was there already.
                if !fm.fileExists(atPath: hosts.path) { try fm.createDirectory(at: hosts, withIntermediateDirectories: false) }
                // A temporary file renamed into place: the browser never reads half a manifest.
                try FilePermissions.writePrivately(content, to: file)
                written.append(file)
            } catch {
                CoreLog.localAPI.error("couldn't write \(file.path, privacy: .public): \(error.localizedDescription, privacy: .public)")
            }
        }
        return written
    }
}
