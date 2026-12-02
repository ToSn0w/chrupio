import XCTest
@testable import ChrupioCore

/// The extension's token: the server's 401 paths, the token file, and the native messaging host that hands it out.
final class ExtensionTokenTests: XCTestCase {
    static let token = String(repeating: "e", count: 64)

    func request(_ path: String, method: String = "POST", body: String = "{}", origin: String? = ExtensionServer.extensionOrigin,
                 authorization: String? = "Bearer \(ExtensionTokenTests.token)") -> HTTPRequest {
        var headers: [String: String] = [:]
        headers["origin"] = origin
        headers["authorization"] = authorization
        return HTTPRequest(method: method, path: path, headers: headers, body: Data(body.utf8))
    }

    func status(_ response: Data) -> Int {
        Int(String(decoding: response, as: UTF8.self).split(separator: " ")[1]) ?? 0
    }

    let event = #"{"type":"meeting","platform":"meet","tabId":3,"inMeeting":true}"#

    func testPostsWithoutTheTokenAreRefusedAndStartNothing() {
        let calls = LockedBox<Int>(0)
        let refused = LockedBox<Int>(0)
        let server = ExtensionServer(port: 0, extensionToken: Self.token, onUnauthenticated: { refused.value += 1 },
                                     onHello: { _ in calls.value += 1 }, onSnapshot: { _ in calls.value += 1 }) { _ in calls.value += 1 }
        let bodies = ["/v1/event": event, "/v1/hello": "{}", "/v1/snapshot": #"{"platform":"slack","snapshot":{}}"#]
        var expectedRefusals = 0
        for (path, body) in bodies {
            for authorization in [nil, "Bearer " + String(repeating: "f", count: 64), "Bearer ", Self.token, "Basic \(Self.token)"] {
                let response = server.respond(to: request(path, body: body, authorization: authorization))
                XCTAssertEqual(status(response), 401, "\(path) with \(authorization ?? "no header")")
                XCTAssertTrue(String(decoding: response, as: UTF8.self).contains(#""ok":false"#))
                expectedRefusals += 1
            }
        }
        XCTAssertEqual(calls.value, 0, "nothing reaches the app")
        XCTAssertEqual(refused.value, expectedRefusals)

        for (path, body) in bodies {
            XCTAssertEqual(status(server.respond(to: request(path, body: body))), 200, path)
        }
        XCTAssertEqual(calls.value, 3)
        XCTAssertEqual(refused.value, expectedRefusals, "a request with the token is not reported")
    }

    func testWrongOriginIsRefusedBeforeTheTokenIsLookedAt() {
        let refused = LockedBox<Int>(0)
        let server = ExtensionServer(port: 0, extensionToken: Self.token, onUnauthenticated: { refused.value += 1 }) { _ in }
        XCTAssertEqual(status(server.respond(to: request("/v1/event", body: event, origin: "https://evil.example"))), 403)
        XCTAssertEqual(status(server.respond(to: request("/v1/event", body: event, origin: nil))), 403)
        XCTAssertEqual(refused.value, 0, "only our extension's origin is told to reload")
    }

    func testServerWithoutATokenRefusesEveryPostAndBlamesNoExtension() {
        let events = LockedBox<Int>(0)
        let refused = LockedBox<Int>(0)
        let server = ExtensionServer(port: 0, onUnauthenticated: { refused.value += 1 }) { _ in events.value += 1 }
        defer { XCTAssertEqual(refused.value, 0, "the app has no key: the extension's copy is not what is wrong") }
        XCTAssertEqual(status(server.respond(to: request("/v1/event", body: event))), 401)
        XCTAssertEqual(status(server.respond(to: request("/v1/event", body: event, authorization: "Bearer "))), 401)
        XCTAssertEqual(events.value, 0)
    }

    func testTheEditTokenDoesNotOpenExtensionRoutesAndTheExtensionTokenDoesNotEdit() async {
        let editToken = String(repeating: "a", count: 64)
        let events = LockedBox<Int>(0)
        let server = ExtensionServer(port: 47811, apiToken: editToken, onEdit: { _ in (200, LocalAPI.EditResponse(ok: true, message: "applied")) },
                                     extensionToken: Self.token) { _ in events.value += 1 }
        XCTAssertEqual(status(server.respond(to: request("/v1/event", body: event, authorization: "Bearer \(editToken)"))), 401)
        XCTAssertEqual(events.value, 0)
        let edit = try! JSONEncoder().encode(LocalAPI.EditRequest(id: UUID(), edit: .rename(title: "x")))
        let withExtensionToken = HTTPRequest(method: "POST", path: LocalAPI.editPath,
                                             headers: ["host": "127.0.0.1:47811", "authorization": "Bearer \(Self.token)"], body: edit)
        let refused = await server.respondToEdit(withExtensionToken)
        XCTAssertEqual(status(refused), 401)
    }

    func testHealthAndPreflightStayOpenAndAllowTheAuthorizationHeader() {
        let refused = LockedBox<Int>(0)
        let server = ExtensionServer(port: 0, version: "9.9", extensionToken: Self.token, onUnauthenticated: { refused.value += 1 }) { _ in }
        let health = String(decoding: server.respond(to: request("/health", method: "GET", authorization: nil)), as: UTF8.self)
        XCTAssertTrue(health.hasPrefix("HTTP/1.1 200"))
        XCTAssertTrue(health.hasSuffix(#"{"ok":true,"app":"Chrupio","version":"9.9"}"#), "health says nothing new")
        XCTAssertFalse(health.contains(Self.token))
        let preflight = String(decoding: server.respond(to: request("/v1/event", method: "OPTIONS", authorization: nil)), as: UTF8.self)
        XCTAssertTrue(preflight.hasPrefix("HTTP/1.1 204"))
        XCTAssertTrue(preflight.contains("Access-Control-Allow-Headers: Content-Type, Authorization\r\n"))
        XCTAssertEqual(refused.value, 0)
    }

    func testExtensionTokenFileIsPrivateAndSeparateFromTheEditToken() throws {
        XCTAssertEqual(LocalAPI.extensionTokenFile.lastPathComponent, "extension-token")
        XCTAssertEqual(LocalAPI.extensionTokenFile.deletingLastPathComponent(), LocalAPI.tokenFile.deletingLastPathComponent())
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("extension-token-\(UUID())", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appendingPathComponent("extension-token")
        let token = try XCTUnwrap(LocalAPI.ensureToken(at: file))
        XCTAssertEqual(token.count, 64)
        XCTAssertEqual(try FileManager.default.attributesOfItem(atPath: file.path)[.posixPermissions] as? Int, 0o600)
        XCTAssertEqual(LocalAPI.ensureToken(at: file), token, "kept across launches")
        XCTAssertNotEqual(LocalAPI.ensureToken(at: folder.appendingPathComponent("local-api-token")), token)

        // Readable by other accounts: never handed out, by the app or the host.
        chmod(file.path, 0o644)
        XCTAssertThrowsError(try LocalAPI.readToken(at: file))
        // Someone else's link in its place is replaced, and its target is left alone.
        let target = folder.appendingPathComponent("target")
        try Data(String(repeating: "x", count: 64).utf8).write(to: target)
        try FileManager.default.removeItem(at: file)
        try FileManager.default.createSymbolicLink(at: file, withDestinationURL: target)
        let replaced = try XCTUnwrap(LocalAPI.ensureToken(at: file))
        XCTAssertNotEqual(replaced, String(repeating: "x", count: 64))
        XCTAssertEqual(try String(contentsOf: target, encoding: .utf8), String(repeating: "x", count: 64))
    }

    // MARK: - Native messaging host

    func unframed(_ data: Data) throws -> [String: Any] {
        XCTAssertEqual(NativeMessagingHost.announcedLength(data.prefix(4)), data.count - 4)
        return try XCTUnwrap(JSONSerialization.jsonObject(with: data.dropFirst(4)) as? [String: Any])
    }

    func testFramingUsesAFourByteNativeLength() {
        let framed = NativeMessagingHost.frame(Data(#"{"ok":false}"#.utf8))
        XCTAssertEqual(Array(framed.prefix(4)), withUnsafeBytes(of: UInt32(12)) { Array($0) })
        XCTAssertEqual(String(decoding: framed.dropFirst(4), as: UTF8.self), #"{"ok":false}"#)
        XCTAssertNil(NativeMessagingHost.announcedLength(Data([1, 2, 3])))
    }

    /// Hands out `data` at most `step` bytes at a time, like a pipe.
    func reader(_ data: Data, step: Int = 3) -> (Int) -> Data? {
        var rest = data
        return { count in
            let part = rest.prefix(min(count, step))
            rest = rest.dropFirst(part.count)
            return Data(part)
        }
    }

    func testReadsOneMessageAcrossShortReads() {
        let message = Data(#"{"kind":"token"}"#.utf8)
        XCTAssertEqual(NativeMessagingHost.readMessage(reader(NativeMessagingHost.frame(message) + Data("extra".utf8))), message)
        XCTAssertNil(NativeMessagingHost.readMessage(reader(Data())), "nothing sent")
        XCTAssertNil(NativeMessagingHost.readMessage(reader(Data([1, 0]))), "header cut short")
        XCTAssertNil(NativeMessagingHost.readMessage(reader(NativeMessagingHost.frame(message).dropLast(2))), "body cut short")
        XCTAssertNil(NativeMessagingHost.readMessage(reader(NativeMessagingHost.frame(Data()))), "empty message")
        let long = Data(repeating: 0x20, count: NativeMessagingHost.maxRequestBytes + 1)
        XCTAssertNil(NativeMessagingHost.readMessage(reader(NativeMessagingHost.frame(long), step: 4096)), "too long")
    }

    func testOnlyTheChrupioExtensionGetsTheToken() throws {
        let ask = Data(#"{"kind":"token"}"#.utf8)
        let ours = ExtensionServer.extensionOrigin + "/"
        XCTAssertEqual(NativeMessagingHost.allowedOrigin, ours)
        let answer = NativeMessagingHost.respond(origin: ours, message: ask) { Self.token }
        XCTAssertEqual(answer.exitCode, 0)
        let reply = try unframed(answer.reply)
        XCTAssertEqual(reply["ok"] as? Bool, true)
        XCTAssertEqual(reply["token"] as? String, Self.token)

        let reads = LockedBox<Int>(0)
        let token: () -> String? = { reads.value += 1; return Self.token }
        let others = [
            "chrome-extension://someotherextensionidsomeotherext/",
            ours + "x",
            ExtensionServer.extensionOrigin + ".evil/",
            "chrome-extension://",
            "",
        ]
        for origin in others {
            let refused = NativeMessagingHost.respond(origin: origin, message: ask, token: token)
            XCTAssertNotEqual(refused.exitCode, 0, origin)
            XCTAssertEqual(String(decoding: refused.reply.dropFirst(4), as: UTF8.self), #"{"ok":false}"#, origin)
        }
        for message in [nil, Data(#"{"kind":"edit"}"#.utf8), Data("{}".utf8), Data("not json".utf8), Data(#"["token"]"#.utf8)] {
            let refused = NativeMessagingHost.respond(origin: ours, message: message, token: token)
            XCTAssertNotEqual(refused.exitCode, 0)
            XCTAssertEqual(String(decoding: refused.reply.dropFirst(4), as: UTF8.self), #"{"ok":false}"#)
        }
        XCTAssertEqual(reads.value, 0, "the token file is read only for a valid request")

        let noToken = NativeMessagingHost.respond(origin: ours, message: ask) { nil }
        XCTAssertNotEqual(noToken.exitCode, 0, "before the app's first run")
        XCTAssertEqual(String(decoding: noToken.reply.dropFirst(4), as: UTF8.self), #"{"ok":false}"#)
    }

    func testHostInvocationIsRecognisedByTheOriginArgument() {
        XCTAssertTrue(NativeMessagingHost.isHostInvocation([ExtensionServer.extensionOrigin + "/"]))
        XCTAssertTrue(NativeMessagingHost.isHostInvocation(["chrome-extension://another/", "--parent-window=0"]))
        XCTAssertFalse(NativeMessagingHost.isHostInvocation([]))
        XCTAssertFalse(NativeMessagingHost.isHostInvocation(["serve"]))
        XCTAssertFalse(NativeMessagingHost.isHostInvocation(["digest", "chrome-extension://x/"]))
    }

    func testRunAnswersOverPipes() throws {
        let input = Pipe(), output = Pipe()
        input.fileHandleForWriting.write(NativeMessagingHost.frame(Data(#"{"kind":"token"}"#.utf8)))
        try input.fileHandleForWriting.close()
        let code = NativeMessagingHost.run(origin: NativeMessagingHost.allowedOrigin, input: input.fileHandleForReading,
                                           output: output.fileHandleForWriting) { Self.token }
        try output.fileHandleForWriting.close()
        XCTAssertEqual(code, 0)
        let reply = try unframed(output.fileHandleForReading.readDataToEndOfFile())
        XCTAssertEqual(reply["token"] as? String, Self.token)
    }

    // MARK: - Host manifest

    func testManifestNamesTheHostAndOnlyOurExtension() throws {
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: NativeMessagingHost.manifest(hostPath: "/Applications/Chrupio.app/Contents/MacOS/chrupio-mcp")) as? [String: Any])
        XCTAssertEqual(json["name"] as? String, "com.chrupio.host")
        XCTAssertEqual(json["type"] as? String, "stdio")
        XCTAssertEqual(json["path"] as? String, "/Applications/Chrupio.app/Contents/MacOS/chrupio-mcp")
        XCTAssertEqual(json["allowed_origins"] as? [String], [ExtensionServer.extensionOrigin + "/"])
        XCTAssertFalse((json["description"] as? String ?? "").isEmpty)
    }

    func testManifestGoesOnlyToBrowsersThatAreInstalledAndIsRewrittenOnlyWhenItChanges() throws {
        let support = FileManager.default.temporaryDirectory.appendingPathComponent("native-hosts-\(UUID())", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: support) }
        let fm = FileManager.default
        let chrome = support.appendingPathComponent("Google/Chrome", isDirectory: true)
        let arc = support.appendingPathComponent("Arc/User Data", isDirectory: true)
        try fm.createDirectory(at: chrome, withIntermediateDirectories: true)
        try fm.createDirectory(at: arc.appendingPathComponent("NativeMessagingHosts"), withIntermediateDirectories: true)
        // A file where a browser's folder would be is not a browser.
        try Data().write(to: support.appendingPathComponent("Vivaldi"))

        let written = NativeMessagingHost.installManifests(hostPath: "/a/chrupio-mcp", applicationSupport: support)
        let chromeManifest = chrome.appendingPathComponent("NativeMessagingHosts/com.chrupio.host.json")
        let arcManifest = arc.appendingPathComponent("NativeMessagingHosts/com.chrupio.host.json")
        XCTAssertEqual(Set(written.map(\.path)), [chromeManifest.path, arcManifest.path])
        XCTAssertEqual(try Data(contentsOf: chromeManifest), NativeMessagingHost.manifest(hostPath: "/a/chrupio-mcp"))
        XCTAssertFalse(fm.fileExists(atPath: support.appendingPathComponent("Chromium").path), "no folder for a browser that isn't installed")
        XCTAssertFalse(fm.fileExists(atPath: support.appendingPathComponent("BraveSoftware").path))
        XCTAssertEqual(try fm.contentsOfDirectory(atPath: chrome.path), ["NativeMessagingHosts"])
        XCTAssertEqual(try fm.contentsOfDirectory(atPath: chrome.appendingPathComponent("NativeMessagingHosts").path), ["com.chrupio.host.json"], "no temporary file left")

        XCTAssertEqual(NativeMessagingHost.installManifests(hostPath: "/a/chrupio-mcp", applicationSupport: support), [], "unchanged")
        // The app moved: the manifest follows it.
        XCTAssertEqual(NativeMessagingHost.installManifests(hostPath: "/b/chrupio-mcp", applicationSupport: support).count, 2)
        XCTAssertTrue(try String(contentsOf: arcManifest, encoding: .utf8).contains("/b/chrupio-mcp"))
    }
}
